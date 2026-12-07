package auth

import (
	"encoding/hex"
	"encoding/json"
	"strings"

	"plainbrowser.com/server/internal/ids"
)

func jsonUnmarshal(b []byte, v any) error { return json.Unmarshal(b, v) }

// removedParts parses removed/<account_id>/<tag hex>.json.
func removedParts(key string) (ids.ID, []byte, bool) {
	parts := strings.Split(key, "/")
	if len(parts) != 3 || parts[0] != "removed" || !strings.HasSuffix(parts[2], ".json") {
		return ids.Nil, nil, false
	}
	id, err := ids.Parse(parts[1])
	if err != nil {
		return ids.Nil, nil, false
	}
	tag, err := hex.DecodeString(strings.TrimSuffix(parts[2], ".json"))
	if err != nil || len(tag) != 32 {
		return ids.Nil, nil, false
	}
	return id, tag, true
}
