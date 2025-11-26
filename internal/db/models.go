package database

import "time"

type Account struct {
	ID         string    `db:"id"`
	UserID     *string   `db:"user_id"`
	Name       *string   `db:"name"`
	MT5Account string    `db:"mt5_account_id"`
	APIKey     string    `db:"api_key"`
	HMACSecret *string   `db:"hmac_secret"`
	PushURL    *string   `db:"push_url"`
	CreatedAt  time.Time `db:"created_at"`
}

type Signal struct {
	ID            string     `db:"id"`
	LeaderID      *string    `db:"leader_id"`
	FollowerID    string     `db:"follower_id"`
	ClientOrderID string     `db:"client_order_id"`
	Symbol        string     `db:"symbol"`
	Side          string     `db:"side"`
	Lots          float64    `db:"lots"`
	OrderType     string     `db:"order_type"`
	Price         *float64   `db:"price"`
	StopLoss      *float64   `db:"stop_loss"`
	TakeProfit    *float64   `db:"take_profit"`
	State         string     `db:"state"`
	Attempts      int        `db:"attempts"`
	LastError     *string    `db:"last_error"`
	CreatedAt     time.Time  `db:"created_at"`
	DeliveredAt   *time.Time `db:"delivered_at"`
	PushedAt      *time.Time `db:"pushed_at"`
	AckedAt       *time.Time `db:"acked_at"`
}
