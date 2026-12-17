#undef NDEBUG
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include "elu.h"

static uint64_t twice(uint64_t n) { return n * 2; }

int main(void) {
    const char src[] = ":main [fn [] [host 2 [host 3 21]]]";
    EluLimits limits = {1000, 4096, 12};
    EluProgram *p = elu_compile(src, strlen(src));
    assert(p);
    EluTask *t = elu_task(p, limits);
    assert(t);
    assert(!elu_register(t, 1, twice));
    assert(elu_register(t, 3, twice));
    EluStep s = elu_step(t, 1000, 0);
    assert(s.tag == ELU_HOST && s.request == 2 && s.value == 42);
    size_t len = elu_save(t, NULL, 0);
    unsigned char *image = malloc(len);
    assert(image && elu_save(t, image, len) == len);
    assert(!elu_restore(image, len, (EluLimits){1000, 4096, 4}));
    EluTask *copy = elu_restore(image, len, limits);
    assert(copy);
    free(image);
    s = elu_step(copy, 100, 17);
    assert(s.tag == ELU_DONE && s.value == 17);
    elu_task_free(copy);
    elu_task_free(t);
    elu_program_free(p);
    return 0;
}
