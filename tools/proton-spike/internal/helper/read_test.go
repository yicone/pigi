package helper

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	proton "github.com/ProtonMail/go-proton-api"
	"github.com/ProtonMail/gopenpgp/v2/crypto"
)

func TestMarkReadNarrowMutationAndRetry(t *testing.T) {
	calls, status := 0, 503
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if r.Method != http.MethodPut || r.URL.Path != "/mail/v4/messages/read" {
			t.Error("unexpected mutation")
		}
		var body struct{ IDs []string }
		if json.NewDecoder(r.Body).Decode(&body) != nil || len(body.IDs) != 1 || body.IDs[0] != "synthetic" {
			t.Error("wrong single-message scope")
		}
		w.Header().Set("Content-Type", "application/json")
		if status != 200 {
			w.WriteHeader(status)
			_, _ = w.Write([]byte(`{"Code":5000,"Error":"private diagnostic"}`))
			return
		}
		_, _ = w.Write([]byte(`{"Code":1000}`))
	}))
	defer server.Close()
	m := proton.New(proton.WithHostURL(server.URL), proton.WithRetryCount(0), proton.WithLogger(quietLogger{}))
	b := &ProtonBackend{manager: m, client: m.NewClient("fixture", "fixture", "fixture"), rings: map[string]*crypto.KeyRing{}, persistent: true}
	defer b.Close()
	call := func(raw string) (any, *Fault) { return b.Call(context.Background(), "mark_read", json.RawMessage(raw)) }
	for _, raw := range []string{`{}`, `{"id":""}`, `{"id":null}`, `{"id":"x","read":false}`, `{"id":"x","ids":["y"]}`, `{"id":"x"} {}`, `{"id":"` + strings.Repeat("x", 1025) + `"}`} {
		if _, fault := call(raw); fault == nil || fault.Code != "invalid_params" {
			t.Fatal("invalid scope accepted")
		}
	}
	if calls != 0 {
		t.Fatal("invalid parameters reached network")
	}
	if _, fault := call(`{"id":"synthetic"}`); fault == nil || fault.Code != "network" || calls != 1 {
		t.Fatal("failure classification or automatic retry")
	}
	status = 200
	for i := 0; i < 2; i++ {
		result, fault := call(`{"id":"synthetic"}`)
		if fault != nil || result.(map[string]bool)["marked_read"] != true {
			t.Fatal("idempotent retry failed")
		}
	}
	if calls != 3 {
		t.Fatal("unexpected retry count")
	}
	for _, method := range []string{"mark_unread", "modify", "trash", "star", "send"} {
		if _, fault := b.Call(context.Background(), method, json.RawMessage(`{"id":"synthetic"}`)); fault == nil || fault.Code != "unknown_method" {
			t.Fatal("expanded write surface")
		}
	}
	b.rings = nil
	if _, fault := call(`{"id":"synthetic"}`); fault == nil || fault.Code != "not_authenticated" || calls != 3 {
		t.Fatal("unauthenticated mutation")
	}
}
