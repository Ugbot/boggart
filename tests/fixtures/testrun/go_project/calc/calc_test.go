package calc

import "testing"

func TestAdd(t *testing.T) {
	if Add(2, 2) != 4 {
		t.Fatal("2+2")
	}
}

func TestBroken(t *testing.T) {
	t.Errorf("Add(1, 1) = %d, want 3", Add(1, 1))
}

func TestSkipped(t *testing.T) {
	t.Skip("not on this host")
}

func TestTable(t *testing.T) {
	for _, c := range []struct {
		name string
		a, b int
	}{{"zero", 0, 0}, {"one", 1, 0}} {
		t.Run(c.name, func(t *testing.T) {
			if Add(c.a, c.b) != c.a+c.b {
				t.Fail()
			}
		})
	}
}
