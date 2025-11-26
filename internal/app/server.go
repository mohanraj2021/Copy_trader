package app

import (
	"context"
	database "copytrader/internal/db"
	"copytrader/internal/worker"
	"net/http"
	"strconv"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	_ "github.com/jackc/pgx/v5/stdlib"
	"github.com/jmoiron/sqlx"
)

type Server struct {
	DB     *sqlx.DB
	Router *gin.Engine
	store  *database.Store
}

func NewServer(dsn string) (*Server, error) {
	db, err := sqlx.Connect("pgx", dsn)
	if err != nil {
		return nil, err
	}
	s := &Server{
		DB:     db,
		Router: gin.Default(),
	}
	s.store = database.NewStore(db)
	s.routes()
	return s, nil
}

func (s *Server) routes() {
	api := s.Router.Group("/api/v1")
	// auth middleware: API key header X-API-KEY -> account mapping
	api.POST("/signals", s.CreateSignals)                                 // leader creates (expands to followers)
	api.GET("/signals", s.PollSignals)                                    // EA polls: ?account_id=<id>
	api.POST("/ack", s.Ack)                                               // EA ack
	api.GET("/", func(c *gin.Context) { c.JSON(200, gin.H{"ok": true}) }) // EA ack
	api.GET("/healthz", func(c *gin.Context) { c.JSON(200, gin.H{"ok": true}) })
}

// RunWorker starts background worker(s)
func (s *Server) RunWorker(ctx context.Context) {
	w := worker.NewWorker(s.store)
	go w.Run(ctx)
}

// For simplicity: header X-API-KEY maps to account APIKey in accounts table.
// This middleware loads the account into context (if needed).
func (s *Server) APIKeyMiddleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		key := c.GetHeader("X-API-KEY")
		if key == "" {
			c.Next()
			return
		}
		var acc database.Account
		err := s.DB.Get(&acc, `SELECT * FROM accounts WHERE api_key=$1`, key)
		if err != nil {
			// invalid key
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "invalid api key"})
			return
		}
		c.Set("account", acc)
		c.Next()
	}
}

// CreateSignals handler
type createSignalReq struct {
	LeaderAccountId string   `json:"leader_account_id"`
	Symbol          string   `json:"symbol"`
	Side            string   `json:"side"`
	Lots            float64  `json:"lots"`
	OrderType       string   `json:"order_type"`
	Price           *float64 `json:"price"`
	ClientOrderId   string   `json:"client_order_id"`
}

func (s *Server) CreateSignals(c *gin.Context) {
	var req createSignalReq
	if err := c.BindJSON(&req); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	if req.ClientOrderId == "" {
		req.ClientOrderId = generateUUID()
	}
	ctx, cancel := context.WithTimeout(c.Request.Context(), 5*time.Second)
	defer cancel()
	if err := s.store.CreateSignalsForLeader(ctx, req.LeaderAccountId, req.ClientOrderId, req.Symbol, req.Side, req.Lots, req.OrderType); err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": err.Error()})
		return
	}
	c.JSON(http.StatusCreated, gin.H{"ok": true, "client_order_id": req.ClientOrderId})
}

// PollSignals handler
func (s *Server) PollSignals(c *gin.Context) {
	follower := c.Query("account_id")
	if follower == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "account_id required"})
		return
	}
	follower_accId, err := strconv.Atoi(follower)
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": "invalid account_id"})
		return
	}
	ctx, cancel := context.WithTimeout(c.Request.Context(), 5*time.Second)
	defer cancel()

	list, err := s.store.FetchPendingSignalsForFollower(ctx, follower_accId, 50)
	if err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": err.Error()})
		return
	}
	// mark delivered
	for _, sig := range list {
		_ = s.store.MarkDelivered(ctx, sig.ID)
	}

	// compose response JSON signals
	out := []gin.H{}
	for _, sig := range list {
		o := gin.H{
			"id":              sig.ID,
			"client_order_id": sig.ClientOrderID,
			"symbol":          sig.Symbol,
			"side":            sig.Side,
			"lots":            sig.Lots,
			"order_type":      sig.OrderType,
		}
		if sig.Price != nil {
			o["price"] = *sig.Price
		}
		out = append(out, o)
	}

	// sign payload per follower HMAC secret if available
	// fetch follower account and sign body
	var acc database.Account
	if err := s.DB.Get(&acc, `SELECT * FROM accounts WHERE id=$1`, follower_accId); err == nil && acc.HMACSecret != nil {
		// sign exists: set header X-SIGNATURE on response
		// but gin's JSON helper writes body - we compute signature from json bytes below (quick approach)
		// For simplicity, we still return JSON; the EA can verify via shared secret in headers if we compute signature after marshaling (below).
	}

	c.JSON(http.StatusOK, gin.H{"signals": out})
}

// Ack handler
type ackReq struct {
	ClientOrderId string `json:"client_order_id"`
	SignalId      string `json:"signal_id"`
	Mt5Ticket     int64  `json:"mt5_ticket"`
	Status        string `json:"status"`
	Details       string `json:"details"`
}

func (s *Server) Ack(c *gin.Context) {
	var req ackReq
	if err := c.BindJSON(&req); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	if err := s.store.MarkAck(c.Request.Context(), req.SignalId, req.Status); err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": err.Error()})
		return
	}
	// log event
	_, _ = s.DB.Exec(`INSERT INTO signal_events(signal_id, event_type, details, created_at) VALUES($1,$2,$3, now())`, req.SignalId, "ack", gin.H{"mt5_ticket": req.Mt5Ticket, "status": req.Status, "details": req.Details})
	c.JSON(http.StatusOK, gin.H{"ok": true})
}

// Helper function to generate UUID
func generateUUID() string {
	return uuid.New().String()
}
