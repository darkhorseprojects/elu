#ifndef ELU_H
#define ELU_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EluRuntime EluRuntime;
typedef struct EluFn EluFn;
typedef struct EluMachine EluMachine;

typedef uint32_t EluTypeId;

/* Built-in primitive TypeId constants (matches src/type.zig). */
enum {
    ELU_TY_UNIT   = 0,
    ELU_TY_BOOL   = 1,
    ELU_TY_SYMBOL = 2,
    ELU_TY_TEXT   = 3,
    ELU_TY_NEVER  = 4,
    ELU_TY_ANY    = 5,
    ELU_TY_HANDLE = 6,
    ELU_TY_I8     = 7,
    ELU_TY_I16    = 8,
    ELU_TY_I32    = 9,
    ELU_TY_I64    = 10,
    ELU_TY_U8     = 11,
    ELU_TY_U16    = 12,
    ELU_TY_U32    = 13,
    ELU_TY_U64    = 14,
    ELU_TY_F32    = 15,
    ELU_TY_F64    = 16
};

typedef struct EluValue {
    EluTypeId ty;
    uint64_t bits;
} EluValue;

typedef enum EluStateKind {
    ELU_STATE_READY  = 0,
    ELU_STATE_YIELD  = 1,
    ELU_STATE_DONE   = 2,
    ELU_STATE_FAILED = 3
} EluStateKind;

typedef struct EluState {
    EluStateKind kind;
    EluValue value;          /* valid when kind == ELU_STATE_DONE */
    uint32_t yield_host_id;  /* valid when kind == ELU_STATE_YIELD */
    const EluValue *yield_args;
    size_t yield_argc;
    const char *fail_reason; /* valid when kind == ELU_STATE_FAILED */
} EluState;

typedef struct EluError {
    uint32_t line;
    uint32_t col;
    uint16_t span;
    const char *origin;
    size_t origin_len;
    const char *msg;
    size_t msg_len;
} EluError;

/* C host callback: return 0 on success and write *out_val; non-zero fails the machine. */
typedef int (*EluHostCallback)(void *user_ctx, EluMachine *m, const EluValue *args, size_t argc, EluValue *out_val);

/* Runtime lifecycle & error inspection */
EluRuntime *elu_runtime_new(void);
void elu_runtime_free(EluRuntime *rt);
void elu_last_error(const EluRuntime *rt, EluError *out_err);

/* Compilation & host authority registration */
EluFn *elu_compile(EluRuntime *rt, const char *src, size_t src_len, uint64_t grants);
void elu_fn_release(EluFn *fn);
int32_t elu_register_host(
    EluRuntime *rt,
    const char *name,
    const EluTypeId *param_tys,
    size_t param_count,
    EluTypeId ret_ty,
    EluHostCallback cb,
    void *user_ctx,
    bool is_async
);

/* Machine execution & stack trace */
EluMachine *elu_machine_new(EluRuntime *rt, EluFn *entry, uint64_t fuel, uint64_t bytes, uint64_t grants);
void elu_machine_close(EluMachine *m);
int elu_advance(EluMachine *m, uint64_t quantum, const EluValue *reply_or_null, EluState *out_state);
size_t elu_stack_trace(const EluMachine *m, char *buf, size_t buf_len);

/* Text value helpers */
int elu_alloc_text(EluMachine *m, const char *data, size_t len, EluValue *out_val);
int elu_borrow_text(const EluMachine *m, EluValue val, const char **out_ptr, size_t *out_len);

/* Portable ELUG checkpoints (free returned buffers with elu_bytes_free) */
uint8_t *elu_view(const EluMachine *m, EluValue val, size_t *out_len);
int elu_restore(EluMachine *m, const uint8_t *bytes, size_t len, EluValue *out_val);
uint8_t *elu_view_machine(const EluMachine *m, size_t *out_len);
uint64_t elu_restore_machine(EluMachine *parent, const uint8_t *bytes, size_t len);
void elu_bytes_free(uint8_t *ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* ELU_H */
