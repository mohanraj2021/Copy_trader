FROM golang:1.21-alpine AS build
WORKDIR /src
COPY . .
RUN apk add --no-cache git
RUN go mod download
RUN CGO_ENABLED=0 GOOS=linux go build -o /app/copytrader ./cmd/api

FROM alpine:3.18
RUN apk add --no-cache ca-certificates
COPY --from=build /app/copytrader /usr/local/bin/copytrader
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/copytrader"]
