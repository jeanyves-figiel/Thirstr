// EN-24 PQ-07: does each Thirstr host negotiate hybrid post-quantum TLS (X25519MLKEM768)?
// Two handshakes per host from outside Fly: one offering ONLY X25519MLKEM768 (succeeds only if the
// server supports it) and one classical (tells "no PQ" apart from "host down").
// Usage: go run . api.thirstr.fun staging.thirstr.fun …  → JSON lines on stdout.
package main

import (
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"time"
)

type Result struct {
	Host  string `json:"host"`
	PQ    bool   `json:"pq"`
	Up    bool   `json:"up"`
	Error string `json:"error,omitempty"`
}

func handshake(addr, name string, curves []tls.CurveID, roots *tls.Config) error {
	d := &net.Dialer{Timeout: 10 * time.Second}
	cfg := &tls.Config{ServerName: name, MinVersion: tls.VersionTLS13, CurvePreferences: curves}
	if roots != nil {
		cfg.RootCAs = roots.RootCAs
	}
	c, err := tls.DialWithDialer(d, "tcp", addr, cfg)
	if err != nil {
		return err
	}
	return c.Close()
}

// Probe checks one host. addr is host:port; base carries test roots (nil = system roots).
func Probe(host, addr string, base *tls.Config) Result {
	r := Result{Host: host}
	if err := handshake(addr, host, []tls.CurveID{tls.X25519}, base); err != nil {
		r.Error = err.Error()
		return r
	}
	r.Up = true
	r.PQ = handshake(addr, host, []tls.CurveID{tls.X25519MLKEM768}, base) == nil
	return r
}

func main() {
	enc := json.NewEncoder(os.Stdout)
	for _, h := range os.Args[1:] {
		if err := enc.Encode(Probe(h, net.JoinHostPort(h, "443"), nil)); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
	}
}
