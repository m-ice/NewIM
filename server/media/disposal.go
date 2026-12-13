package media

import "context"

// ObjectDisposer is restricted to maintenance against the authoritative store.
// ConfirmAbsent never removes a file restored after a completed disposition.
type ObjectDisposer interface {
	RemoveVerified(context.Context, string, ObjectInfo) error
	ConfirmAbsent(context.Context, string) error
}
