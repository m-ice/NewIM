package user

import (
	"testing"
	"time"
)

func TestCancellationDeadline(t *testing.T) {
	start := time.Date(2026, 1, 1, 15, 0, 0, 0, time.FixedZone("local", 8*60*60))
	deadline := time.Date(2026, 1, 31, 7, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		now       time.Time
		withdrawn bool
		want      string
	}{
		{deadline.Add(-time.Microsecond), false, "pending"},
		{deadline, false, "expired"},
		{deadline.Add(time.Microsecond), false, "expired"},
		{deadline, true, "withdrawn"},
	} {
		receipt := CancellationAt(start, tc.now, tc.withdrawn)
		if receipt.State != tc.want || receipt.Deadline != deadline || receipt.RequestedAt != start.UTC() {
			t.Errorf("at %v withdrawn=%t: got %+v, want %s and deadline %v", tc.now, tc.withdrawn, receipt, tc.want, deadline)
		}
	}
}
