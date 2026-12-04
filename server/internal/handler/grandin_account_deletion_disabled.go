package handler

import "net/http"

// AccountDeletionDisabled is a Grandin change for gate condition C4: protect the only account and its board.
func (h *Handler) AccountDeletionDisabled(w http.ResponseWriter, r *http.Request) {
	writeError(w, http.StatusForbidden, "Account deletion is turned off on this server. Your account and board are unchanged.")
}
