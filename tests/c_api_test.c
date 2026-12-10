#include "elu.h"
#include <assert.h>
#include <string.h>

static int host_add(void *ctx, EluMachine *m, const EluValue *args, size_t argc, EluValue *out_val) {
    (void)m;
    int64_t bias = *(int64_t *)ctx;
    assert(argc == 2);
    int64_t a = (int64_t)args[0].bits;
    int64_t b = (int64_t)args[1].bits;
    out_val->ty = ELU_TY_I64;
    out_val->bits = (uint64_t)(a + b + bias);
    return 0;
}

int main(void) {
    EluRuntime *rt = elu_runtime_new();
    assert(rt != NULL);

    /* 1. Compile error + span inspection */
    const char *bad = "[+ 1 missing_var]";
    assert(elu_machine_open(rt, bad, strlen(bad), 100000, 1024 * 1024, 0) == NULL);
    EluError err;
    elu_last_error(rt, &err);
    assert(err.line == 1 && err.span == 11 && err.msg_len > 0);

    /* 2. Register C host callback & call from Elu via pure yield + dispatch */
    int64_t bias = 100;
    EluTypeId params[2] = { ELU_TY_I64, ELU_TY_I64 };
    int32_t hid = elu_register_host(rt, "c/add", params, 2, ELU_TY_I64, host_add, &bias);
    assert(hid >= 0);

    const char *src = "[let f [import :host :c :add]] [f 20 22]";
    EluMachine *m = elu_machine_open(rt, src, strlen(src), 100000, 1024 * 1024, 1ULL << (uint32_t)hid);
    assert(m != NULL);
    EluState st;
    assert(elu_advance(m, 100000, NULL, &st) == 0);
    assert(st.kind == ELU_STATE_YIELD && st.yield_host_id == (uint32_t)hid && st.yield_argc == 2);
    EluValue rep;
    assert(elu_dispatch_yield(m, &rep) == 0);
    assert(elu_advance(m, 100000, &rep, &st) == 0);
    assert(st.kind == ELU_STATE_DONE && st.value.ty == ELU_TY_I64 && (int64_t)st.value.bits == 142);

    /* 3. Text value + portable ELUG view/restore round-trip */
    EluValue tv;
    assert(elu_alloc_text(m, "hello-c", 7, &tv) == 0);
    size_t snap_len = 0;
    uint8_t *snap = elu_view(m, tv, &snap_len);
    assert(snap != NULL && snap_len > 0);
    EluValue rv;
    assert(elu_restore(m, snap, snap_len, &rv) == 0);
    elu_bytes_free(snap, snap_len);
    const char *txt_ptr = NULL;
    size_t txt_len = 0;
    assert(elu_borrow_text(m, rv, &txt_ptr, &txt_len) == 0);
    assert(txt_len == 7 && memcmp(txt_ptr, "hello-c", 7) == 0);
    elu_machine_close(m);

    /* 4. Runtime failure + Elu stack trace */
    const char *fail_src =
        "[let boom [lambda [x i64] [/ 1 x] i64]]\n"
        "[+ 1 [boom 0]]\n";
    EluMachine *fm = elu_machine_open(rt, fail_src, strlen(fail_src), 10000, 1024 * 1024, 0);
    assert(fm != NULL);
    assert(elu_advance(fm, 10000, NULL, &st) == 0);
    assert(st.kind == ELU_STATE_FAILED && st.fail_reason != NULL);
    char trace[256];
    size_t tlen = elu_stack_trace(fm, trace, sizeof(trace));
    assert(tlen > 0 && strstr(trace, "boom") != NULL);
    elu_machine_close(fm);

    elu_runtime_free(rt);
    return 0;
}
