package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAccountDeletionRoutesDisabledForHumanSession(t *testing.T) {
	if testPool == nil {
		t.Skip("no database connection")
	}
	ctx := context.Background()
	for _, route := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/api/me/deletion/preflight"},
		{http.MethodPost, "/api/me/deletion/code"},
		{http.MethodPost, "/api/me/deletion"},
	} {
		t.Run(route.path, func(t *testing.T) {
			req := httptest.NewRequest(route.method, route.path, nil)
			req.Header.Set("Authorization", "Bearer "+testToken)
			rec := httptest.NewRecorder()
			testServer.Config.Handler.ServeHTTP(rec, req)
			if rec.Code != http.StatusForbidden {
				t.Fatalf("status = %d, want 403: %s", rec.Code, rec.Body.String())
			}
			var body struct {
				Error string `json:"error"`
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
				t.Fatalf("decode response: %v", err)
			}
			if want := "Account deletion is turned off on this server. Your account and board are unchanged."; body.Error != want {
				t.Fatalf("error = %q, want %q", body.Error, want)
			}
			for _, row := range []struct {
				table string
				id    string
			}{
				{"\"user\"", testUserID},
				{"workspace", testWorkspaceID},
			} {
				var count int
				if err := testPool.QueryRow(ctx, "SELECT count(*) FROM "+row.table+" WHERE id = $1", row.id).Scan(&count); err != nil {
					t.Fatalf("query %s: %v", row.table, err)
				}
				if count != 1 {
					t.Fatalf("%s row count = %d, want 1", row.table, count)
				}
			}
		})
	}
}
