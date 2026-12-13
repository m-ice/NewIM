package user

import "time"

type RetentionClass string

const (
	Message        RetentionClass = "message"
	Media          RetentionClass = "media"
	RecallAudit    RetentionClass = "recall_audit"
	ReportEvidence RetentionClass = "report_evidence"
	AllData        RetentionClass = "all"
)

// RetentionPolicy is the policy and hold snapshot for a single account.
// A nil Holds map means the hold check hasn't completed.
type RetentionPolicy struct {
	Periods map[RetentionClass]time.Duration
	Holds   map[RetentionClass]bool
}

// CanPurge applies only to otherwise deletable copies. A shared record cannot
// become private by reaching a time limit.
func (p RetentionPolicy) CanPurge(class RetentionClass, since, now time.Time) bool {
	switch class {
	case Message, Media, RecallAudit, ReportEvidence:
	default:
		return false
	}
	if p.Holds == nil || p.Holds[AllData] || p.Holds[class] || since.IsZero() || now.IsZero() {
		return false
	}
	period := p.Periods[class]
	return period > 0 && !now.Before(since.Add(period))
}
