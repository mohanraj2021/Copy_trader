package utils

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
)

func HMACSignHex(secret string, payload []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write(payload)
	return hex.EncodeToString(mac.Sum(nil))
}

func HMACVerifyHex(secret string, payload []byte, sigHex string) bool {
	expected := HMACSignHex(secret, payload)
	return hmac.Equal([]byte(expected), []byte(sigHex))
}
