package main

import (
	"net/http"
	"os"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		os.Exit(1)
	}
	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Get(os.Args[1])
	if err != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
		os.Exit(1)
	}
	if len(os.Args) > 2 {
		if _, err := os.Stat(os.Args[2]); err != nil {
			os.Exit(1)
		}
	}
}
