// Writes rows with 10,000 random station names, the same ones every time.
// Usage: gen10k ROWS LONGEST_NAME > FILE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

enum { NAMES = 10000 };

static uint64_t state = 42;

static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

int main(int argc, char **argv) {
    static char name[NAMES][104], buffer[1 << 20];
    static int length[NAMES];
    long rows = argc == 3 ? atol(argv[1]) : 0;
    int longest = argc == 3 ? atoi(argv[2]) : 0;
    if (rows < 1 || longest < 4 || longest > 100) {
        fprintf(stderr, "usage: gen10k ROWS LONGEST_NAME(4-100) > FILE\n");
        return 2;
    }
    for (int i = 0; i < NAMES; i++) {
        length[i] = 4 + next() % (longest - 3);
        for (int j = 0; j < length[i]; j++) name[i][j] = 'a' + next() % 26;
        // The first three letters make every name different.
        name[i][0] = 'A' + i % 26;
        name[i][1] = 'a' + i / 26 % 26;
        name[i][2] = 'a' + i / 676;
    }
    setvbuf(stdout, buffer, _IOFBF, sizeof buffer);
    for (long i = 0; i < rows; i++) {
        int k = next() % NAMES;
        int tenths = (int)(next() % 1999) - 999;
        fwrite(name[k], 1, length[k], stdout);
        printf(";%s%d.%d\n", tenths < 0 ? "-" : "", abs(tenths) / 10, abs(tenths) % 10);
    }
    return fflush(stdout) != 0;
}
