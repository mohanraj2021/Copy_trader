package worker

import (
	"bytes"
	"context"
	database "copytrader/internal/db"
	utils "copytrader/internal/util"
	"encoding/json"
	"fmt"
	"net/http"
	"time"
)

type Worker struct {
	store  *database.Store
	client *http.Client
}

func NewWorker(store *database.Store) *Worker {
	return &Worker{
		store:  store,
		client: &http.Client{Timeout: 6 * time.Second},
	}
}

func (w *Worker) Run(ctx context.Context) {
	ticker := time.NewTicker(3 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			w.processOnce(ctx)
		}
	}
}

// processOnce: try to push recent DELIVERED signals to follower push_url (if configured)
// If push fails, increment attempts; after max attempts mark FAILED.
func (w *Worker) processOnce(ctx context.Context) {
	// fetch a small batch of signals for which state = DELIVERED and attempts < 5
	var signals []database.Signal
	// simple query; for production use SELECT FOR UPDATE SKIP LOCKED in tx
	signals, err := w.store.FetchDeliveredSignalsForPush(ctx, 50)
	if err != nil || len(signals) == 0 {
		// requeue stale DELIVERED signals older than 60s
		_, _ = w.store.RequeueStaleDelivered(ctx, 30*time.Second)
		return
	}

	for _, s := range signals {
		// fetch follower account for push_url & hmac_secret
		var acc database.Account
		acc, err := w.store.GetAccountByID(ctx, s.FollowerID)
		if err != nil {
			continue
		}
		if acc.PushURL == nil || *acc.PushURL == "" {
			// no push URL; skip pushing
			continue
		}

		// build payload
		payload := map[string]interface{}{
			"id":              s.ID,
			"client_order_id": s.ClientOrderID,
			"symbol":          s.Symbol,
			"side":            s.Side,
			"lots":            s.Lots,
			"order_type":      s.OrderType,
		}
		b, _ := json.Marshal(map[string]interface{}{"signals": []interface{}{payload}})
		req, _ := http.NewRequestWithContext(ctx, "POST", *acc.PushURL, bytes.NewReader(b))
		req.Header.Set("Content-Type", "application/json")
		// optionally sign
		if acc.HMACSecret != nil {
			sig := utils.HMACSignHex(*acc.HMACSecret, b)
			req.Header.Set("X-SIGNATURE", sig)
		}
		// try push
		resp, err := w.client.Do(req)
		if err != nil {
			errmsg := err.Error()
			_ = w.store.MarkPushed(ctx, s.ID, &errmsg)
			continue
		}
		resp.Body.Close()
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			_ = w.store.MarkPushed(ctx, s.ID, nil)
		} else {
			errmsg := fmt.Sprintf("push status %d", resp.StatusCode)
			_ = w.store.MarkPushed(ctx, s.ID, &errmsg)
		}
	}
}
