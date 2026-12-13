package services

import "testing"

// TestCalcAchievement 锁定达成率计算。
func TestCalcAchievement(t *testing.T) {
	cases := []struct {
		name           string
		target, actual float64
		want           float64
	}{
		{"目标0→0(避免除零)", 0, 100, 0},
		{"目标负→0", -10, 100, 0},
		{"刚好达成→100", 100, 100, 100},
		{"超额达成→150", 100, 150, 150},
		{"未达成→50", 100, 50, 50},
		{"实际0→0", 100, 0, 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := calcAchievement(c.target, c.actual); got != c.want {
				t.Fatalf("calcAchievement(%v, %v) = %v, want %v", c.target, c.actual, got, c.want)
			}
		})
	}
}

func TestMobileDealQuota(t *testing.T) {
	db := regressionDB(t)
	admin := testIdentity("1", "12")
	requireNoError(t, db.Exec("INSERT INTO crm_followup (id,tenant_id,user_id,customer_id,stage_after,created_at) VALUES(901,1,10,100,5,'2026-12-01'),(902,1,10,100,5,'2026-12-05'),(903,1,11,100,5,'2026-12-06'),(904,1,10,101,5,'2027-01-03')").Error)
	req := DealRequest{Month: "2026-12", UserID: "10", Target: 2}
	requireNoError(t, SetDealTarget(admin, req))
	out, err := DealBoard(admin, req)
	requireNoError(t, err)
	if out.Actual != 2 || out.Target != 2 {
		t.Fatal(out)
	}
	out, err = DealBoard(testIdentity("1", "10"), req)
	requireNoError(t, err)
	if out.Actual != 1 || out.Rate != 50 {
		t.Fatal(out)
	}
}
