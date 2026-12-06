#include <stdint.h>

struct sample { int64_t value; };
static const struct sample *borrowed;

void remember(const struct sample *s) {
    borrowed = s;
}

int64_t read_and_forget(void) {
    int64_t value = borrowed->value;
    borrowed = 0;
    return value;
}

