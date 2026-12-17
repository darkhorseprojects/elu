#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "elu.h"

int main(int argc, char **argv) {
    const char source[] = ":main [fn [] [let v [yield 13]] [+ v 7]]";
    const EluLimits limits = {10000, 4096, 0};
    assert(!elu_compile("]", 1));
    EluProgram *p = elu_compile(source, strlen(source));
    assert(p);
    EluTask *t = elu_task(p, limits);
    elu_program_free(p);
    assert(t);
    assert(elu_step(t, 1, 0).tag == ELU_QUANTUM);
    EluStep s = elu_step(t, 100, 0);
    assert(s.tag == ELU_YIELD && s.value == 13);
    size_t len = elu_save(t, NULL, 0);
    unsigned char *image = malloc(len);
    assert(image && elu_save(t, image, len) == len && !memcmp(image, "ELUI", 4));
    assert(!elu_restore(image, len - 1, limits));
    if (argc == 2) {
        FILE *f = fopen(argv[1], "wb");
        assert(f && fwrite(image, 1, len, f) == len && fclose(f) == 0);
    } else if (argc == 3) {
        FILE *f = fopen(argv[2], "rb");
        assert(f && fread(image, 1, len, f) == len);
        assert(fgetc(f) == EOF && fclose(f) == 0);
    }
    EluTask *copy = elu_restore(image, len, limits);
    free(image);
    assert(copy);
    s = elu_step(copy, 100, 35);
    assert(s.tag == ELU_DONE && s.value == 42);
    assert(elu_step(t, 100, 35).value == s.value);
    elu_task_free(copy);
    elu_task_free(t);
    return 0;
}
