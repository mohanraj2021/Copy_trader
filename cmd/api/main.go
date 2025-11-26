package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"time"

	"copytrader/internal/app"
)

func main() {
	dsn := os.Getenv("DATABASE_DSN")
	if dsn == "" {
		dsn = "postgresql://root:admin@localhost:5432/copytrade?sslmode=disable"
	}
	srv, err := app.NewServer(dsn)
	if err != nil {
		log.Fatal(err)
	}

	httpSrv := &http.Server{
		Addr:         ":8080",
		Handler:      srv.Router,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 15 * time.Second,
	}

	go srv.RunWorker(context.Background())

	log.Println("API listening on :8080")
	if err := httpSrv.ListenAndServe(); err != nil {
		log.Fatal(err)
	}
}
