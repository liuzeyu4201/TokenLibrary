package api_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"testing"

	"github.com/google/uuid"
	"tokenlibrary/internal/api"
	"tokenlibrary/internal/jobs"
	"tokenlibrary/internal/testdb"
)

func TestPersonalExchange(t *testing.T) {
	st, cfg := testdb.Start(t)
	defer st.Close()
	ts := httptest.NewServer(api.New(cfg, st, &jobs.Runner{S: st}))
	defer ts.Close()
	type device struct {
		id      uuid.UUID
		session string
		proof   []byte
	}
	login := func(id uuid.UUID, b byte) device {
		var result struct{ Data struct{ SessionToken string } }
		res := post(t, ts.URL+"/api/v1/auth/login", fmt.Sprintf(`{"username":"token","password":"local-dev-pass","deviceId":%q}`, id), "", "", "")
		mustJSON(t, read(t, res), &result)
		return device{id, result.Data.SessionToken, bytes.Repeat([]byte{b}, 32)}
	}
	mac := login(uuid.New(), 1)
	phone := login(uuid.New(), 2)
	other := login(uuid.New(), 3)
	sameID := login(mac.id, 4)
	vault := uuid.New()
	call := func(d device, action string, status int, additional map[string]any) map[string]any {
		t.Helper()
		data := map[string]any{"space": vault, "action": action, "credential": d.proof}
		for k, v := range additional {
			data[k] = v
		}
		raw, _ := json.Marshal(data)
		res := post(t, ts.URL+"/api/v1/sync/people", string(raw), d.session, st.Epoch.String(), "")
		body := read(t, res)
		if res.StatusCode != status {
			t.Fatalf("%s: got %d expected %d %s", action, res.StatusCode, status, body)
		}
		var value map[string]any
		mustJSON(t, body, &value)
		return value
	}
	call(mac, "create", 200, nil)
	call(mac, "create", 200, nil)
	call(other, "create", 403, nil)
	call(sameID, "sync", 403, nil)
	call(phone, "sync", 403, nil)
	invite := map[string]any{"invitation": bytes.Repeat([]byte{7}, 32), "wrapped": bytes.Repeat([]byte{9}, 60)}
	call(mac, "invite", 200, invite)
	if call(phone, "join", 200, invite)["wrapped"] == nil || call(phone, "join", 200, invite)["wrapped"] == nil {
		t.Fatal("lost pairing response cannot be retried")
	}
	call(other, "join", 403, invite)
	change := map[string]any{"id": uuid.New(), "sealed": bytes.Repeat([]byte{6}, 32)}
	request := map[string]any{"changes": []any{change}}
	call(mac, "sync", 200, request)
	call(mac, "sync", 200, request)
	if result := call(phone, "sync", 200, nil); result["latest"] != float64(1) || len(result["changes"].([]any)) != 1 {
		t.Fatal("lost or duplicated operation")
	}
	change["sealed"] = bytes.Repeat([]byte{9}, 32)
	call(mac, "sync", 409, request)
	call(phone, "sync", 409, map[string]any{"after": 2})
	call(phone, "sync", 200, map[string]any{"after": 1})
	if call(phone, "join", 200, invite)["wrapped"] != nil {
		t.Fatal("consumed pairing returned key")
	}
	call(mac, "revoke", 200, map[string]any{"target": phone.id})
	call(phone, "sync", 403, nil)
	call(phone, "join", 403, invite)
	fresh := login(phone.id, 5)
	call(fresh, "join", 403, invite)
	invite["invitation"] = bytes.Repeat([]byte{8}, 32)
	call(mac, "invite", 200, invite)
	call(fresh, "join", 200, invite)
	call(phone, "sync", 403, nil)
	call(fresh, "sync", 200, nil)
	call(mac, "sync", 200, nil)
	// Enforce the grant expiry even for an otherwise valid family session.
	call(mac, "invite", 200, invite)
	if _, err := st.Pool.Exec(t.Context(), "UPDATE personal_spaces SET expires_at=now()-interval '1 second' WHERE id=$1", vault); err != nil {
		t.Fatal(err)
	}
	call(other, "join", 403, invite)
	call(mac, "revoke", 403, map[string]any{"target": mac.id})
	for range 3 {
		batch := []any{}
		for range 16 {
			batch = append(batch, map[string]any{"id": uuid.New(), "sealed": bytes.Repeat([]byte{7}, 32)})
		}
		call(mac, "sync", 200, map[string]any{"changes": batch})
	}
	page := call(fresh, "sync", 200, map[string]any{"after": 1})
	if page["latest"] != float64(49) || len(page["changes"].([]any)) != 32 {
		t.Fatal("first page has wrong cursor or size")
	}
	page = call(fresh, "sync", 200, map[string]any{"after": 33})
	if len(page["changes"].([]any)) != 16 {
		t.Fatal("second page incomplete")
	}
	call(other, "erase", 403, nil)
	call(mac, "erase", 200, nil)
	call(mac, "create", 403, nil)
	call(fresh, "sync", 403, nil)
	var remaining int
	if err := st.Pool.QueryRow(t.Context(), "SELECT count(*) FROM personal_changes WHERE space=$1", vault).Scan(&remaining); err != nil || remaining != 0 {
		t.Fatalf("records after erase: %d %v", remaining, err)
	}
	vault = uuid.New()
	call(fresh, "create", 200, nil)
	// Restore changes the library epoch. A restored membership must never resume automatically.
	if _, err := st.Pool.Exec(t.Context(), "UPDATE personal_spaces SET epoch=$1 WHERE id=$2", uuid.New(), vault); err != nil {
		t.Fatal(err)
	}
	call(fresh, "sync", 403, nil)
	call(mac, "create", 403, nil)
	var count int
	if err := st.Pool.QueryRow(t.Context(), "SELECT count(*) FROM changes").Scan(&count); err != nil || count != 0 {
		t.Fatalf("private mutation leaked to ordinary changes: %d %v", count, err)
	}
}
