package database

import (
	"context"
	"database/sql"
	"math/rand"
	"time"

	"github.com/jmoiron/sqlx"
)

type Store struct {
	db *sqlx.DB
}

func NewStore(db *sqlx.DB) *Store { return &Store{db: db} }

// CreateSignalsForLeader: expands leader signal to all active followers.
// For demo, we just create a signal for the leader as its own follower if no mapping.
func (s *Store) CreateSignalsForLeader(ctx context.Context, leaderID, clientOrderID, symbol, side string, lots float64, orderType string) error {
	// find followers
	var followers []string
	err := s.db.SelectContext(ctx, &followers, `SELECT follower_account_id FROM leader_followers WHERE leader_account_id=$1 AND active=true`, leaderID)
	if err != nil && err != sql.ErrNoRows {
		return err
	}
	if len(followers) == 0 {
		// fallback: create for leader itself
		followers = append(followers, leaderID)
	}

	tx, err := s.db.BeginTxx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			tx.Rollback()
		} else {
			tx.Commit()
		}
	}()

	for _, f := range followers {
		// id := uuid.New().String()
		id := int32(rand.Int())
		_, err = tx.ExecContext(ctx, `INSERT INTO signals (id, leader_id, follower_id, client_order_id, symbol, side, lots, order_type, state, created_at)
            VALUES ($1,$2,$3,$4,$5,$6,$7,$8,'PENDING',now()) ON CONFLICT DO NOTHING`, id, leaderID, f, clientOrderID, symbol, side, lots, orderType)
		if err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) FetchPendingSignalsForFollower(ctx context.Context, followerID int, limit int) ([]Signal, error) {
	var list []Signal
	err := s.db.SelectContext(ctx, &list, `SELECT * FROM signals WHERE follower_id=$1 AND state='PENDING' ORDER BY created_at LIMIT $2`, followerID, limit)
	return list, err
}

func (s *Store) MarkDelivered(ctx context.Context, signalID string) error {
	_, err := s.db.ExecContext(ctx, `UPDATE signals SET state='DELIVERED', delivered_at=now() WHERE id=$1`, signalID)
	return err
}

func (s *Store) MarkPushed(ctx context.Context, signalID string, errMsg *string) error {
	if errMsg == nil {
		_, err := s.db.ExecContext(ctx, `UPDATE signals SET state='PUSHED', pushed_at=now() WHERE id=$1`, signalID)
		return err
	}
	_, err := s.db.ExecContext(ctx, `UPDATE signals SET attempts = attempts + 1, last_error = $1 WHERE id=$2`, *errMsg, signalID)
	return err
}

func (s *Store) MarkAck(ctx context.Context, signalID, status string) error {
	_, err := s.db.ExecContext(ctx, `UPDATE signals SET state=$1, acked_at=now() WHERE id=$2`, status, signalID)
	return err
}

// Requeue delivered but unacked signals older than ttl back to PENDING
func (s *Store) RequeueStaleDelivered(ctx context.Context, ttl time.Duration) (int64, error) {
	res, err := s.db.ExecContext(ctx, `UPDATE signals SET state='PENDING', attempts=attempts+1, last_error='requeued' WHERE state='DELIVERED' AND delivered_at < now() - $1::interval`, ttl.String())
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// FetchDeliveredSignalsForPush returns delivered signals ready to be pushed
func (s *Store) FetchDeliveredSignalsForPush(ctx context.Context, limit int) ([]Signal, error) {
	var list []Signal
	query := `SELECT * FROM signals WHERE state='DELIVERED' AND attempts < 5 ORDER BY delivered_at LIMIT $1`
	err := s.db.SelectContext(ctx, &list, query, limit)
	return list, err
}

func (s *Store) GetAccountByID(ctx context.Context, accountID string) (Account, error) {
	var acc Account
	err := s.db.GetContext(ctx, &acc, `SELECT * FROM accounts WHERE id=$1`, accountID)
	return acc, err
}
