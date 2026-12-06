package main

import (
	"crypto/tls"
	"crypto/x509"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func server(t *testing.T, curves []tls.CurveID) (string, *tls.Config) {
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	s.TLS = &tls.Config{CurvePreferences: curves}
	s.StartTLS()
	t.Cleanup(s.Close)
	pool := x509.NewCertPool()
	pool.AddCert(s.Certificate())
	return s.Listener.Addr().String(), &tls.Config{RootCAs: pool}
}

func TestPQServer(t *testing.T) {
	addr, roots := server(t, []tls.CurveID{tls.X25519MLKEM768, tls.X25519})
	if r := Probe("example.com", addr, roots); !r.Up || !r.PQ {
		t.Fatalf("want up+pq, got %+v", r)
	}
}

func TestClassicalServer(t *testing.T) {
	addr, roots := server(t, []tls.CurveID{tls.X25519})
	if r := Probe("example.com", addr, roots); !r.Up || r.PQ {
		t.Fatalf("want up, no pq, got %+v", r)
	}
}

func TestDown(t *testing.T) {
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	addr := l.Addr().String()
	l.Close()
	if r := Probe("example.com", addr, nil); r.Up || r.PQ || r.Error == "" {
		t.Fatalf("want down, got %+v", r)
	}
}
