#ifndef ELU_H
#define ELU_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EluRuntime EluRuntime;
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
    ELU_TY_I64    = 6,
    ELU_TY_U8     = 7,
    ELU_TY_U16    = 8,
    ELU_TY_U32    = 9,
    ELU_TY_U64    = 10,
    ELU_TY_F32    = 11,
    ELU_TY_F64    = 12,
    ELU_TY_HANDLE = 13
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

/* Host authority registration (every host call yields uniformly) */
int32_t elu_register_host(
    EluRuntime *rt,
    const char *name,
    const EluTypeId *param_tys,
    size_t param_count,
    EluTypeId ret_ty,
    EluHostCallback cb,
    void *user_ctx
);

/* Unified Machine lifecycle & execution */
EluMachine *elu_machine_open(EluRuntime *rt, const char *src, size_t src_len, uint64_t fuel, uint64_t bytes, uint64_t grants);
void elu_machine_close(EluMachine *m);
int elu_advance(EluMachine *m, uint64_t quantum, const EluValue *reply_or_null, EluState *out_state);
int elu_dispatch_yield(EluMachine *m, EluValue *out_reply);
size_t elu_stack_trace(const EluMachine *m, char *buf, size_t buf_len);

/* Text value helpers */
int elu_alloc_text(EluMachine *m, const char *data, size_t len, EluValue *out_val);
int elu_borrow_text(const EluMachine *m, EluValue val, const char **out_ptr, size_t *out_len);

/* Portable ELUG v1 checkpoints (free returned buffers with elu_bytes_free) */
uint8_t *elu_view(const EluMachine *m, EluValue val, size_t *out_len);
int elu_restore(EluMachine *m, const uint8_t *bytes, size_t len, EluValue *out_val);
uint8_t *elu_view_machine(const EluMachine *m, size_t *out_len);
uint64_t elu_restore_machine(EluMachine *parent, const uint8_t *bytes, size_t len);
void elu_bytes_free(uint8_t *ptr, size_t len);

/* Native extension ABI (declared via :ext in pkg.elu) */
typedef EluHostCallback EluExtCb;

typedef struct EluExtHost {
    EluRuntime *rt;
    int32_t (*register_host)(EluRuntime *rt, const char *name, const uint32_t *param_tys, size_t param_count, uint32_t ret_ty, EluExtCb cb, void *user_ctx);
    int (*alloc_text)(EluMachine *m, const uint8_t *data, size_t len, EluValue *out);
    int (*alloc_bytes)(EluMachine *m, const uint8_t *data, size_t len, EluValue *out);
    int (*borrow_bytes)(const EluMachine *m, EluValue val, const uint8_t **out_ptr, size_t *out_len);
    int (*register_handle)(EluMachine *m, void *ptr, void (*close_fn)(void *), uint8_t tag, uint64_t *out_handle);
    void *(*get_handle)(EluMachine *m, uint64_t handle, uint8_t tag);
    int (*close_handle)(EluMachine *m, uint64_t handle);
    uint32_t (*intern_vec)(EluRuntime *rt, uint32_t elem_ty);
    uint32_t (*intern_opt)(EluRuntime *rt, uint32_t inner_ty);
    uint32_t (*intern_node)(EluRuntime *rt, const char *const *names, const uint32_t *tys, size_t count);
    int (*alloc_slots)(EluMachine *m, uint32_t ty, const EluValue *vals, size_t count, EluValue *out);
    int (*borrow_slots)(const EluMachine *m, EluValue val, const uint64_t **out_slots, size_t *out_len);
    uint64_t (*intern_sym)(EluRuntime *rt, const uint8_t *ptr, size_t len);
    uint32_t (*intern_union)(EluRuntime *rt, const char *const *names, const uint32_t *tys, size_t count);
    int (*alloc_union)(EluMachine *m, uint32_t union_ty, uint32_t tag, EluValue val, EluValue *out);
    int (*borrow_union)(const EluMachine *m, EluValue val, uint32_t *out_tag, EluValue *out_val);
} EluExtHost;

typedef bool (*EluExtInitFn)(const EluExtHost *host);

#ifdef __cplusplus
}
#endif

#endif /* ELU_H */
