initmigarate:
	migrate create -ext sql -dir database/migration -seq init_schema

postgres:
	sudo docker run --name postgres-copy-trade -p 5432:5432 -e POSTGRES_USER=root -e POSTGRES_PASSWORD=admin -d postgres:latest 
	
postgres-start:
	sudo docker start postgres-copy-trade

createdb:
	sudo docker exec -it postgres-copy-trade createdb --username=root --owner=root copytrade

migrateup:
	migrate -path database/migration -database "postgres://root:admin@localhost:5432/copytrade?sslmode=disable" -verbose up

migratedown:
	migrate -path database/migration -database "postgres://root:admin@localhost:5432/copytrade?sslmode=disable" -verbose down

build:
	sudo docker build -t bestosys-service:latest .

C:\Program Files\MetaTrader 5\MQL5\Experts\copy_tader.mq5

Z:\home\mohan\Downloads\copy_tader_with_queue.mq5