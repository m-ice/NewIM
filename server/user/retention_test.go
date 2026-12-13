package user

import (
	"testing"
	"time"
)

func TestRetentionByClass(t *testing.T) {
	start := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	classes := []RetentionClass{Message, Media, RecallAudit, ReportEvidence}
	for i, class := range classes {
		period := time.Duration(i+1) * 24 * time.Hour
		deadline := start.Add(period)
		policy := RetentionPolicy{Periods: map[RetentionClass]time.Duration{class: period}, Holds: map[RetentionClass]bool{}}
		if policy.CanPurge(class, start, deadline.Add(-time.Nanosecond)) || !policy.CanPurge(class, start, deadline) {
			t.Fatalf("%s: wrong expiration boundary", class)
		}
		for _, other := range classes {
			if other != class && policy.CanPurge(other, start, deadline.Add(WithdrawalPeriod)) {
				t.Fatalf("%s used %s retention period", other, class)
			}
		}
		policy.Holds[class] = true
		if policy.CanPurge(class, start, deadline) {
			t.Fatalf("%s: hold ignored", class)
		}
		delete(policy.Holds, class)
		policy.Holds[AllData] = true
		if policy.CanPurge(class, start, deadline) {
			t.Fatalf("%s: account hold ignored", class)
		}
	}
}

func TestRetentionRequiresVerifiedRules(t *testing.T) {
	start := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	now := start.Add(WithdrawalPeriod * 2)
	policy := RetentionPolicy{Periods: map[RetentionClass]time.Duration{Media: time.Second}}
	if policy.CanPurge(Media, start, now) {
		t.Fatal("unverified holds permitted cleanup")
	}
	policy.Holds = map[RetentionClass]bool{}
	if policy.CanPurge(Media, time.Time{}, now) || policy.CanPurge(Media, start, time.Time{}) {
		t.Fatal("missing timestamp permitted cleanup")
	}
	for _, period := range []time.Duration{-time.Second, 0} {
		policy.Periods[Media] = period
		if policy.CanPurge(Media, start, now) {
			t.Fatal("invalid duration permitted cleanup")
		}
	}
	for _, class := range []RetentionClass{"", AllData, "other"} {
		policy.Periods[class] = time.Second
		if policy.CanPurge(class, start, now) {
			t.Fatal("unknown class permitted cleanup")
		}
	}
}
