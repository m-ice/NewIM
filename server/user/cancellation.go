package user

import (
	"context"
	"time"
)

const (
	GroupOwner          Code = "USER_GROUP_OWNER"
	CancellationPending Code = "USER_CANCELLATION_PENDING"
	CancellationExpired Code = "USER_CANCELLATION_EXPIRED"

	ApplyCancellation    = "apply"
	WithdrawCancellation = "withdraw"
	CancellationStatus   = "status"
	WithdrawalPeriod     = 30 * 24 * time.Hour
)

type CancellationRequest struct {
	UserID    string
	RequestID string
	Action    string
}

func (r CancellationRequest) Valid() bool {
	return ValidID(r.UserID) && ValidID(r.RequestID) &&
		(r.Action == ApplyCancellation || r.Action == WithdrawCancellation || r.Action == CancellationStatus)
}

type Cancellation struct {
	State       string    `json:"state"`
	RequestedAt time.Time `json:"requestedAt"`
	Deadline    time.Time `json:"deadline"`
}

// CancellationAt derives the state from the original receipt, including after a retry.
func CancellationAt(start, now time.Time, withdrawn bool) Cancellation {
	start = start.UTC()
	result := Cancellation{State: "pending", RequestedAt: start, Deadline: start.Add(WithdrawalPeriod)}
	if withdrawn {
		result.State = "withdrawn"
	} else if !now.Before(result.Deadline) {
		result.State = "expired"
	}
	return result
}

type CancellationStore interface {
	AccountCancellation(context.Context, CancellationRequest) (Cancellation, error)
}
