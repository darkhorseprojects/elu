#ifndef ELU_H
#define ELU_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct EluProgram EluProgram;
typedef struct EluTask EluTask;
typedef struct { uint64_t fuel, memory, auth; } EluLimits;
typedef struct { uint32_t tag, trap; uint64_t value, request; } EluStep;
enum { ELU_DONE, ELU_YIELD, ELU_QUANTUM, ELU_HOST, ELU_TRAP };
enum { ELU_NONE, ELU_BOUNDS, ELU_DIVISION, ELU_CONVERSION, ELU_MEMORY,
       ELU_STACK, ELU_FUEL, ELU_AUTHORITY, ELU_ASSERTION, ELU_BYTE };

EluProgram *elu_compile(const char *source, size_t length);
void elu_program_free(EluProgram *);
EluTask *elu_task(EluProgram *, EluLimits);
void elu_task_free(EluTask *);
bool elu_register(EluTask *, uint64_t id, uint64_t (*intrinsic)(uint64_t));
EluStep elu_step(EluTask *, uint64_t quantum, uint64_t reply);
size_t elu_save(EluTask *, unsigned char *out, size_t capacity);
EluTask *elu_restore(const unsigned char *image, size_t length, EluLimits policy);
#endif
