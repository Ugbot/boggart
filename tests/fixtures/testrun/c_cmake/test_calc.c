#include <stdio.h>
#include <string.h>
#include "calc.h"

static int check(const char *what, int got, int want) {
  if (got == want) return 0;
  fprintf(stderr, "%s: got %d, want %d\n", what, got, want);
  return 1;
}

int main(int argc, char **argv) {
  const char *t = argc > 1 ? argv[1] : "";
  if (!strcmp(t, "adds")) return check("add(2, 3)", add(2, 3), 5);
  if (!strcmp(t, "clamps"))
    return check("clamp(9, 0, 5)", clamp(9, 0, 5), 5) | check("clamp(-1, 0, 5)", clamp(-1, 0, 5), 0);
  fprintf(stderr, "no such test: %s\n", t);
  return 2;
}
