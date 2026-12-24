/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#include <algorithm>
#include <atomic>
#include <chrono>
#include <ctime>
#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <vector>
#include <unordered_map>
#include <unordered_set>
#include <unordered_map>
#include <sys/stat.h>
#if defined(LEAN_WINDOWS)
#include <io.h>
#else
#include <unistd.h>
#endif
#if defined(__linux__)
#include <sys/vfs.h>
#endif
#include "runtime/io.h"
#include "runtime/alloc.h"
#include "runtime/object.h"
#include "runtime/exception.h"
#include "runtime/object_ref.h"
#include "runtime/string_ref.h"
#include "runtime/thread.h"
#include "util/name.h"
#include "util/nat.h"
#include "kernel/expr.h"
#define XXH_INLINE_ALL
#include "library/xxhash.h"
#ifndef LEAN_EMSCRIPTEN
// The low-level SHA-256 calls cost ~30% less per small message than a reused EVP context.
#define OPENSSL_SUPPRESS_DEPRECATED
#include <openssl/sha.h>
#endif

/* Meaning digests for usage cutoff (`Lean.ModuleUsage`): the first 128 bits of a SHA-256. An expression's
digest is a Merkle hash: each node hashes a tag for its kind, its own fields and its children's digests, with
every variable-length field length-prefixed, so equal digests mean structurally equal terms up to what the binder
and `mdata` modes leave out, unless SHA-256 collides. */
namespace lean {
/* `Lean.ModuleUsage.mdataBytes`: an `mdata` payload's encoding, equal for two payloads exactly when they are `==`. */
extern "C" object * lean_usage_mdata_bytes(obj_arg m);
/* `Lean.ModuleUsage.mdataBorrowed`: whether an `mdata` node with this payload is a `[borrowed]` annotation. */
extern "C" uint8 lean_usage_mdata_borrowed(obj_arg m);
namespace {
constexpr size_t digest_size = 16;
struct digest { unsigned char b[digest_size]; };

inline size_t ptr_index(object const * k, unsigned shift) {
    return static_cast<size_t>((reinterpret_cast<uint64_t>(k) * 0x9E3779B97F4A7C15ull) >> shift);
}

#ifndef LEAN_EMSCRIPTEN
class hasher {
    SHA256_CTX    m_ctx;
    unsigned char m_buf[64];
    size_t        m_len = 0;
    void put(void const * p, size_t n) {
        if (m_len + n > sizeof(m_buf)) {
            SHA256_Update(&m_ctx, m_buf, m_len);
            m_len = 0;
            if (n > sizeof(m_buf)) { SHA256_Update(&m_ctx, p, n); return; }
        }
        memcpy(m_buf + m_len, p, n);
        m_len += n;
    }
public:
    explicit hasher(unsigned char tag) { SHA256_Init(&m_ctx); u8(tag); }
    /* No tag: for bytes that must hash as `Lean.ModuleUsage.Enc.finish` hashes an `Enc` buffer. */
    hasher() { SHA256_Init(&m_ctx); }
    hasher & u8(unsigned char v) { put(&v, 1); return *this; }
    hasher & u64(uint64_t v) {
        unsigned char b[8];
        for (int i = 0; i < 8; i++) b[i] = static_cast<unsigned char>(v >> (8 * i));
        put(b, 8);
        return *this;
    }
    hasher & str(char const * s, size_t n) { u64(n); put(s, n); return *this; }
    hasher & dig(digest const & d) { put(d.b, digest_size); return *this; }
    /* Lean keeps every `Nat` below `LEAN_MAX_SMALL_NAT` boxed, so the tag separates values, not encodings. */
    hasher & nat_val(nat const & n) {
        if (n.is_small()) return u8(0).u64(n.get_small_value());
        std::string s = n.to_std_string();
        return u8(1).str(s.data(), s.size());
    }
    /* `Lean.ModuleUsage.Enc.nat`: the decimal digits `toString` writes, as `Enc.str`. */
    hasher & enc_nat(nat const & n) {
        if (!n.is_small()) {
            std::string s = n.to_std_string();
            return str(s.data(), s.size());
        }
        return enc_nat(static_cast<uint64_t>(n.get_small_value()));
    }
    hasher & enc_nat(uint64_t v) {
        char b[20];
        size_t i = sizeof(b);
        do { b[--i] = static_cast<char>('0' + v % 10); v /= 10; } while (v != 0);
        return str(b + i, sizeof(b) - i);
    }
    digest finish() {
        SHA256_Update(&m_ctx, m_buf, m_len);
        unsigned char md[SHA256_DIGEST_LENGTH];
        SHA256_Final(md, &m_ctx);
        digest d;
        memcpy(d.b, md, digest_size);
        return d;
    }
};

/* Open-addressing map from object pointers to digests. Keys are objects reachable from the call's borrowed arguments,
so they stay alive, and distinct, for the whole call. */
class ptr_digest_map {
    struct slot { object * k; digest v; };
    std::vector<slot> m_slots;
    size_t            m_size = 0;
    unsigned          m_shift;
    size_t index(object * k) const {
        return ptr_index(k, m_shift);
    }
    void place(object * k, digest const & v) {
        size_t mask = m_slots.size() - 1;
        size_t i = index(k);
        while (m_slots[i].k != nullptr && m_slots[i].k != k) i = (i + 1) & mask;
        if (m_slots[i].k == nullptr) m_size++;
        m_slots[i] = slot{k, v};
    }
public:
    // Small at first: a digester is made per digest call, most of which see few distinct objects.
    ptr_digest_map():m_slots(size_t(1) << 4, slot{nullptr, {}}), m_shift(64 - 4) {}
    digest const * find(object * k) const {
        size_t mask = m_slots.size() - 1;
        for (size_t i = index(k);; i = (i + 1) & mask) {
            slot const & s = m_slots[i];
            if (s.k == k) return &s.v;
            if (s.k == nullptr) return nullptr;
        }
    }
    void insert(object * k, digest const & v) {
        if (2 * (m_size + 1) > m_slots.size()) {
            std::vector<slot> old(m_slots.size() * 2, slot{nullptr, {}});
            old.swap(m_slots);
            m_shift--;
            m_size = 0;
            for (slot const & s : old)
                if (s.k != nullptr) place(s.k, s.v);
        }
        place(k, v);
    }
};

enum : unsigned char {
    tag_name = 1, tag_name_str, tag_name_num,
    tag_level_zero = 10, tag_level_succ, tag_level_max, tag_level_imax, tag_level_param, tag_level_mvar,
    tag_bvar = 20, tag_fvar, tag_mvar, tag_sort, tag_const, tag_app, tag_lam, tag_pi, tag_let, tag_nat_lit,
    tag_str_lit, tag_proj, tag_mdata, tag_mdata_data, tag_exprs = 40
};

/* `Lean.ModuleUsage.BinderMode`: what of a binder counts besides its domain. */
enum class binder_mode : unsigned char { none = 0, infos = 1, names_infos = 2 };
/* `Lean.ModuleUsage.MDataMode`: what of an `mdata` node counts besides its expression. */
enum class mdata_mode : unsigned char { none = 0, compiler_read = 1, eqv = 2 };

class digester {
    binder_mode           m_mode;
    mdata_mode            m_mdata_mode;
    ptr_digest_map        m_exprs, m_names, m_levels, m_mdata;
    std::vector<object *> m_todo;
    std::vector<object *> m_parts;

    digest name_digest(name const & n) {
        if (digest const * d = m_names.find(n.raw())) return *d;
        m_parts.clear();
        for (name const * p = &n; !p->is_anonymous(); p = &p->get_prefix()) m_parts.push_back(p->raw());
        hasher h(tag_name);
        h.u64(m_parts.size());
        for (size_t i = m_parts.size(); i-- > 0;) {
            name const & c = TO_REF(name, m_parts[i]);
            if (c.is_string()) h.u8(tag_name_str).str(c.get_string().data(), c.get_string().num_bytes());
            else h.u8(tag_name_num).nat_val(c.get_numeral());
        }
        digest r = h.finish();
        m_names.insert(n.raw(), r);
        return r;
    }

    digest level_digest(level const & l) {
        if (digest const * d = m_levels.find(l.raw())) return *d;
        digest r;
        switch (kind(l)) {
        case level_kind::Zero:  r = hasher(tag_level_zero).finish(); break;
        case level_kind::Succ:  r = hasher(tag_level_succ).dig(level_digest(succ_of(l))).finish(); break;
        case level_kind::Max:
            r = hasher(tag_level_max).dig(level_digest(max_lhs(l))).dig(level_digest(max_rhs(l))).finish(); break;
        case level_kind::IMax:
            r = hasher(tag_level_imax).dig(level_digest(imax_lhs(l))).dig(level_digest(imax_rhs(l))).finish(); break;
        case level_kind::Param: r = hasher(tag_level_param).dig(name_digest(param_id(l))).finish(); break;
        case level_kind::MVar:  r = hasher(tag_level_mvar).dig(name_digest(mvar_id(l))).finish(); break;
        }
        m_levels.insert(l.raw(), r);
        return r;
    }

    digest child(expr const & e) { return *m_exprs.find(e.raw()); }

    digest mdata_digest(kvmap const & m) {
        if (digest const * d = m_mdata.find(m.raw())) return *d;
        hasher h(tag_mdata_data);
        if (m_mdata_mode == mdata_mode::compiler_read) {
            h.u8(lean_usage_mdata_borrowed(m.to_obj_arg()));
        } else {
            object * bytes = lean_usage_mdata_bytes(m.to_obj_arg());
            h.str(reinterpret_cast<char const *>(lean_sarray_cptr(bytes)), lean_sarray_size(bytes));
            lean_dec(bytes);
        }
        digest r = h.finish();
        m_mdata.insert(m.raw(), r);
        return r;
    }

    /* `e`'s digest, given its children's in `m_exprs`. */
    digest node_digest(expr const & e) {
        switch (e.kind()) {
        case expr_kind::BVar:  return hasher(tag_bvar).nat_val(bvar_idx(e)).finish();
        case expr_kind::FVar:  return hasher(tag_fvar).dig(name_digest(fvar_name(e))).finish();
        case expr_kind::MVar:  return hasher(tag_mvar).dig(name_digest(mvar_name(e))).finish();
        case expr_kind::Sort:  return hasher(tag_sort).dig(level_digest(sort_level(e))).finish();
        case expr_kind::Const: {
            unsigned n = 0;
            for (level const & l : const_levels(e)) { (void)l; n++; }
            hasher h(tag_const);
            h.dig(name_digest(const_name(e))).u64(n);
            for (level const & l : const_levels(e)) h.dig(level_digest(l));
            return h.finish();
        }
        case expr_kind::App:   return hasher(tag_app).dig(child(app_fn(e))).dig(child(app_arg(e))).finish();
        case expr_kind::Lambda: case expr_kind::Pi: {
            hasher h(is_lambda(e) ? tag_lam : tag_pi);
            if (m_mode == binder_mode::names_infos) h.dig(name_digest(binding_name(e)));
            if (m_mode != binder_mode::none) h.u8(static_cast<unsigned char>(binding_info(e)));
            return h.dig(child(binding_domain(e))).dig(child(binding_body(e))).finish();
        }
        case expr_kind::Let: {
            hasher h(tag_let);
            if (m_mode == binder_mode::names_infos) h.dig(name_digest(let_name(e)));
            h.u8(let_nondep(e) ? 1 : 0);
            return h.dig(child(let_type(e))).dig(child(let_value(e))).dig(child(let_body(e))).finish();
        }
        case expr_kind::Lit: {
            literal const & v = lit_value(e);
            if (v.kind() == literal_kind::Nat) return hasher(tag_nat_lit).nat_val(v.get_nat()).finish();
            return hasher(tag_str_lit).str(v.get_string().data(), v.get_string().num_bytes()).finish();
        }
        case expr_kind::MData:
            if (m_mdata_mode == mdata_mode::none) return child(mdata_expr(e));
            return hasher(tag_mdata).dig(mdata_digest(mdata_data(e))).dig(child(mdata_expr(e))).finish();
        case expr_kind::Proj:
            return hasher(tag_proj).dig(name_digest(proj_sname(e))).nat_val(proj_idx(e))
                .dig(child(proj_expr(e))).finish();
        }
        lean_unreachable();
    }

    void push_if_new(expr const & e) {
        if (m_exprs.find(e.raw()) == nullptr) m_todo.push_back(e.raw());
    }

public:
    digester(binder_mode mode, mdata_mode mdata):m_mode(mode), m_mdata_mode(mdata) {}

    /* Children first, with an explicit stack: proof terms can nest deeper than the C stack allows. */
    digest expr_digest(expr const & root) {
        push_if_new(root);
        while (!m_todo.empty()) {
            object * o = m_todo.back();
            if (m_exprs.find(o) != nullptr) { m_todo.pop_back(); continue; }
            expr const & e = TO_REF(expr, o);
            size_t pending = m_todo.size();
            switch (e.kind()) {
            case expr_kind::App:    push_if_new(app_fn(e)); push_if_new(app_arg(e)); break;
            case expr_kind::Lambda: case expr_kind::Pi:
                push_if_new(binding_domain(e)); push_if_new(binding_body(e)); break;
            case expr_kind::Let:    push_if_new(let_type(e)); push_if_new(let_value(e)); push_if_new(let_body(e)); break;
            case expr_kind::MData:  push_if_new(mdata_expr(e)); break;
            case expr_kind::Proj:   push_if_new(proj_expr(e)); break;
            default: break;
            }
            if (m_todo.size() != pending) continue;
            m_todo.pop_back();
            m_exprs.insert(o, node_digest(e));
        }
        return child(root);
    }
};

/* Hash the representation that ordinary module compaction preserves, never an inferred Lean
type. In particular, Expr.Data is ordinary constructor scalar storage here. */
class object_digester {
    /* An object under way, whose children `next - 1` down to 0 are still to enter. */
    struct frame {
        object * o;
        size_t   next;
        bool     memo;  // whether `o`'s digest goes into `m_done`
    };
    /* Also holds the digests of the boxed scalars of at least `small_scalars`: a scalar's key is odd, so it never
    equals an object's address. */
    ptr_digest_map m_done;
    std::vector<frame> m_stack;
    /* The digests of the entered children of the objects of `m_stack`, each object's last child lowest. */
    std::vector<digest> m_vals;
    static constexpr size_t small_scalars = 256;
    /* `m_small[v]`, the digest of the boxed scalar `v`, is set once bit `v` of `m_small_known` is. */
    digest   m_small[small_scalars];
    uint64_t m_small_known[small_scalars / 64] = {};

    static object * deferred_value(object * o) {
        switch (lean_ptr_tag(o)) {
        case LeanThunk: return lean_thunk_get(o);
        case LeanTask: return lean_task_get(o);
        case LeanPromise: return reinterpret_cast<object *>(lean_to_promise(o)->m_result);
        default: return nullptr;
        }
    }
    digest scalar_digest(object * o) {
        size_t v = lean_unbox(o);
        if (v < small_scalars) {
            uint64_t bit = uint64_t(1) << (v % 64);
            if (!(m_small_known[v / 64] & bit)) {
                m_small[v] = hasher(50).u64(v).finish();
                m_small_known[v / 64] |= bit;
            }
            return m_small[v];
        }
        if (digest const * d = m_done.find(o)) return *d;
        digest r = hasher(50).u64(v).finish();
        m_done.insert(o, r);
        return r;
    }
    /* Child `i` of `o`, an object that `enter` gave children. */
    static object * child(object * o, size_t i) {
        unsigned tag = lean_ptr_tag(o);
        if (tag <= LeanMaxCtorTag) return lean_ctor_get(o, static_cast<unsigned>(i));
        if (tag == LeanArray) return lean_array_cptr(o)[i];
        return deferred_value(o);
    }
    /* Starts the digest of `o`, which is not a scalar: pushes it on `m_vals` if known, else pushes a frame for `o`,
    forcing a deferred value. False, with both stacks cleared, if `o` is a reference. */
    bool enter(object * o) {
        if (o == nullptr) {  // in no Lean value; hashes as the zero digest
            m_vals.push_back(digest{});
            return true;
        }
        // A count of exactly one (-1 when multi-threaded) means that only the parent we came from reaches `o`.
        int rc = lean_internal_get_rc(o);
        bool memo = rc != 1 && rc != -1;
        if (memo) {
            if (digest const * d = m_done.find(o)) {
                m_vals.push_back(*d);
                return true;
            }
        }
        unsigned tag = lean_ptr_tag(o);
        if (tag == LeanRef) {
            m_stack.clear();
            m_vals.clear();
            return false;
        }
        size_t n = 0;
        if (tag <= LeanMaxCtorTag) n = lean_ctor_num_objs(o);
        else if (tag == LeanArray) n = lean_array_size(o);
        else if (tag == LeanThunk || tag == LeanTask || tag == LeanPromise) n = deferred_value(o) != nullptr;
        m_stack.push_back(frame{o, n, memo});
        return true;
    }
    /* The digest of `o`, whose entered children's digests end `m_vals`; pops those. */
    digest node_digest(object * o) {
        size_t top = m_vals.size();
        // Field order reads `m_vals` downwards: children were entered last first.
        auto child_digest = [&](object * c) { return lean_is_scalar(c) ? scalar_digest(c) : m_vals[--top]; };
        unsigned tag = lean_ptr_tag(o);
        hasher h(51);
        h.u64(tag);
        if (tag <= LeanMaxCtorTag) {
            unsigned n = lean_ctor_num_objs(o);
            h.u64(n);
            for (unsigned i = 0; i < n; ++i) h.dig(child_digest(lean_ctor_get(o, i)));
            size_t prefix = sizeof(lean_ctor_object) + n * sizeof(void *);
            size_t scalars = lean_object_data_byte_size(o) - prefix;
            h.str(reinterpret_cast<char const *>(lean_ctor_scalar_cptr(o)), scalars);
        } else {
            switch (tag) {
            case LeanArray:
                h.u64(lean_array_size(o));
                for (size_t i = 0; i < lean_array_size(o); ++i) h.dig(child_digest(lean_array_cptr(o)[i]));
                break;
            case LeanScalarArray:
                h.u64(lean_sarray_elem_size(o)).str(
                    reinterpret_cast<char const *>(lean_sarray_cptr(o)),
                    lean_sarray_size(o) * lean_sarray_elem_size(o));
                break;
            case LeanString:
                h.u64(lean_string_len(o)).str(lean_string_cstr(o), lean_string_size(o) - 1);
                break;
            case LeanMPZ:
                h.nat_val(TO_REF(nat, o));
                break;
            case LeanThunk: case LeanTask: case LeanPromise: {
                object * v = deferred_value(o);
                h.u8(v != nullptr);
                if (v) h.dig(child_digest(v));
                break;
            }
            default:
                throw exception("usage digest cannot store a closure or external object");
            }
        }
        m_vals.resize(top);
        return h.finish();
    }
public:
    // User-provided, so that `object_digester()` does not zero `m_small`.
    object_digester() {}
    /* False if `root` reaches a reference. The memo outlives a run, failed or not, so one digester can take several
    roots of one call. Depth first, each object's children last first, with explicit stacks: terms can nest deeper
    than the C stack allows. */
    bool run(object * root, digest & result) {
        if (lean_is_scalar(root)) {
            result = scalar_digest(root);
            return true;
        }
        if (!enter(root)) return false;
        while (!m_stack.empty()) {
            frame & f = m_stack.back();
            if (f.next != 0) {
                object * c = child(f.o, --f.next);
                if (!lean_is_scalar(c) && !enter(c)) return false;
                continue;
            }
            digest d = node_digest(f.o);
            if (f.memo) m_done.insert(f.o, d);
            m_stack.pop_back();
            m_vals.push_back(d);
        }
        result = m_vals.back();
        m_vals.pop_back();
        return true;
    }
};
#endif

/* A `Lean.ModuleUsage.Digest`: a structure of two `UInt64`s, the digest's bytes read big-endian. */
obj_res mk_digest_obj(digest const & d) {
    uint64_t hi = 0, lo = 0;
    for (size_t i = 0; i < 8; i++) hi = (hi << 8) | d.b[i];
    for (size_t i = 8; i < digest_size; i++) lo = (lo << 8) | d.b[i];
    object * r = lean_alloc_ctor(0, 0, 2 * sizeof(uint64_t));
    lean_ctor_set_uint64(r, 0, hi);
    lean_ctor_set_uint64(r, sizeof(uint64_t), lo);
    return r;
}
}

extern "C" LEAN_EXPORT obj_res lean_usage_digest_bytes(b_obj_arg bytes) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    unsigned char md[SHA256_DIGEST_LENGTH];
    SHA256_CTX ctx;
    SHA256_Init(&ctx);
    SHA256_Update(&ctx, lean_sarray_cptr(bytes), lean_sarray_size(bytes));
    SHA256_Final(md, &ctx);
    digest d;
    memcpy(d.b, md, digest_size);
    return mk_digest_obj(d);
#endif
}

/* `Lean.ModuleUsage.sha256`: all 32 bytes. */
extern "C" LEAN_EXPORT obj_res lean_usage_sha256(b_obj_arg bytes) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    object * r = lean_alloc_sarray(1, SHA256_DIGEST_LENGTH, SHA256_DIGEST_LENGTH);
    SHA256_CTX ctx;
    SHA256_Init(&ctx);
    SHA256_Update(&ctx, lean_sarray_cptr(bytes), lean_sarray_size(bytes));
    SHA256_Final(lean_sarray_cptr(r), &ctx);
    return r;
#endif
}

extern "C" LEAN_EXPORT obj_res lean_usage_obj_digest(b_obj_arg o) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    digest d;
    if (!object_digester().run(o, d)) return box(0);
    object * result = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(result, 0, mk_digest_obj(d));
    return result;
#endif
}

/* `lean_usage_obj_digest` of each element of `values`, by one digester, so an object several elements share is hashed
once. */
extern "C" LEAN_EXPORT obj_res lean_usage_obj_digests(b_obj_arg values) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    size_t n = lean_array_size(values);
    object_digester od;
    // Every run before any allocation: a run throws on a closure or external object.
    std::vector<std::pair<bool, digest>> ds(n);
    for (size_t i = 0; i < n; i++) ds[i].first = od.run(lean_array_cptr(values)[i], ds[i].second);
    object * r = lean_alloc_array(n, n);
    for (size_t i = 0; i < n; i++)
        lean_array_set_core(r, i, ds[i].first ? mk_option_some(mk_digest_obj(ds[i].second)) : mk_option_none());
    return r;
#endif
}

extern "C" LEAN_EXPORT obj_res lean_usage_expr_digest(uint8 mode, uint8 mdata, b_obj_arg e) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    return mk_digest_obj(digester(static_cast<binder_mode>(mode), static_cast<mdata_mode>(mdata))
        .expr_digest(TO_REF(expr, e)));
#endif
}

/* One digest of an array of expressions, by one digester, so subterms they share are digested once. */
extern "C" LEAN_EXPORT obj_res lean_usage_exprs_digest(uint8 mode, uint8 mdata, b_obj_arg es) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("usage digests require OpenSSL");
#else
    digester d(static_cast<binder_mode>(mode), static_cast<mdata_mode>(mdata));
    size_t n = lean_array_size(es);
    std::vector<digest> ds;
    ds.reserve(n);
    for (size_t i = 0; i < n; i++) ds.push_back(d.expr_digest(TO_REF(expr, lean_array_cptr(es)[i])));
    hasher h(tag_exprs);
    h.u64(n);
    for (digest const & x : ds) h.dig(x);
    return mk_digest_obj(h.finish());
#endif
}

namespace {
/* Opens `path` as `lean_io_prim_handle_mk` opens it, so processes spawned meanwhile do not inherit the descriptor;
returns an IO error result or `nullptr` in `err`. */
FILE * open_for_digest(b_obj_arg path, obj_res & err) {
    err = nullptr;
    char const * fname = string_cstr(path);
    if (strlen(fname) != lean_string_size(path) - 1) {
        err = mk_embedded_nul_error(path);
        return nullptr;
    }
#if defined(LEAN_WINDOWS)
    int fd = open(fname, O_RDONLY | O_BINARY | O_NOINHERIT);
#else
    int fd = open(fname, O_RDONLY | O_CLOEXEC);
#endif
    if (fd == -1) {
        int e = errno;
        lean_io_record_observe(fname, "digest", nullptr, 0, nullptr);
        err = io_result_mk_error(decode_io_error(e, path));
        return nullptr;
    }
    // A read of compile-time code, through any of `fileDigest`, `fileDigestStamped` and `readFileStamped`
    lean_io_record_fd(fname, "digest", fd, 0);
    FILE * f = fdopen(fd, "rb");
    if (f == nullptr) {
        int e = errno;
        close(fd);
        err = io_result_mk_error(decode_io_error(e, path));
    } else {
        // The bytes the primitive reads, which its result describes (`read_record_entry::read`)
        lean_io_record_read_handle(fname, "digest", fd, f);
    }
    return f;
}

/* The XXH3-128 hash of the rest of `f`'s bytes, read in fixed-size chunks, as a `Digest` (`hi` is its high 64 bits,
so `Digest.hex` prints it as `xxhsum -H2` does); `nullptr` with `errno` set if a read fails. Does not close `f`. */
object * digest_stream(FILE * f) {
    constexpr size_t chunk = 1 << 18;
    std::unique_ptr<unsigned char[]> buf(new unsigned char[chunk]);  // not zero-filled: only bytes `fread` wrote are hashed
    XXH3_state_t state;
    XXH3_128bits_reset(&state);
    size_t n;
    while ((n = fread(buf.get(), 1, chunk, f)) > 0) {
        XXH3_128bits_update(&state, buf.get(), n);
        lean_io_record_read_bytes(f, buf.get(), n);
    }
    if (ferror(f)) return nullptr;
    XXH128_hash_t h = XXH3_128bits_digest(&state);
    object * r = lean_alloc_ctor(0, 0, 2 * sizeof(uint64_t));
    lean_ctor_set_uint64(r, 0, h.high64);
    lean_ctor_set_uint64(r, sizeof(uint64_t), h.low64);
    return r;
}

#if !defined(LEAN_WINDOWS)
/* The fields of a `stat` that every write, truncation, rename over the path, link, unlink or attribute change
through the file system changes: the file (device, inode), its size, its modification and status-change times, and its
kind (`st_mode & S_IFMT`) (`Lean.ModuleUsage.FileStamp`, whose fields are all `UInt64`, in this order). */
constexpr unsigned stamp_fields = 8;
void stamp_of(struct stat const & st, uint64_t (&s)[stamp_fields]) {
#if defined(__APPLE__)
    struct timespec const & mt = st.st_mtimespec;
    struct timespec const & ct = st.st_ctimespec;
#else
    struct timespec const & mt = st.st_mtim;
    struct timespec const & ct = st.st_ctim;
#endif
    s[0] = static_cast<uint64_t>(st.st_dev);
    s[1] = static_cast<uint64_t>(st.st_ino);
    s[2] = static_cast<uint64_t>(st.st_size);
    s[3] = static_cast<uint64_t>(mt.tv_sec);
    s[4] = static_cast<uint64_t>(mt.tv_nsec);
    s[5] = static_cast<uint64_t>(ct.tv_sec);
    s[6] = static_cast<uint64_t>(ct.tv_nsec);
    s[7] = static_cast<uint64_t>(st.st_mode & S_IFMT);
}

object * mk_stamp(uint64_t const (&s)[stamp_fields]) {
    object * r = lean_alloc_ctor(0, 0, stamp_fields * sizeof(uint64_t));
    for (unsigned i = 0; i < stamp_fields; i++) lean_ctor_set_uint64(r, i * sizeof(uint64_t), s[i]);
    return r;
}
#endif

/* How long before a read begins a file's status-change time must lie for the stamp taken around the read to stand for
the bytes read: longer than the lag behind CLOCK_REALTIME of the clock that stamps the file. Let `t` be the realtime
clock read before the read's first `fstat`, `c1` the status-change time that `fstat` sees, and `c2` the one any change
made after it sets. The file system's clock trails `t` by at most `lag`, so `c2 >= t - lag`, and `c1 < t - bound`, so
`c2 > c1` when `bound >= lag`: the second `fstat` sees every such change. The clock must be read before the first
`fstat`: read after the read, the age says nothing about a change made during the read in `c1`'s own tick.

Linux stamps ext4, XFS, Btrfs and tmpfs inodes from the coarse realtime clock (or, with multigrain timestamps, a
finer one), which advances once per jiffy, so `lag` is at most one jiffy, `clock_getres(CLOCK_REALTIME_COARSE)`. The
bound is four jiffies and no less than 50 ms, as margin for late timer ticks and clock slew. These file systems record
nanoseconds, so a zero nanosecond field marks whole-second timestamps (ext4 with 128-byte inodes, for example), which
get the general bound. Every other file system, one `statfs` cannot identify, and a jiffy `clock_getres` does not
report get 2 s: longer than any file system's granularity (FAT's is 2 s for modification times), including those whose
timestamps may come from another host's clock (NFS, FUSE, 9p) or from another file system underneath (overlayfs).

No bound covers two cases: a backwards step of the realtime clock, after which a later change would have to land on
exactly the recorded tick; and a file rewritten in place, because one `write` sets the status-change time before it
copies the bytes, so a copy that stalls past the bound after the reader's first `fstat` leaves a stamp that stands
for mixed bytes. Usage sidecars are therefore never written in place (`Lean.ModuleUsage.writeFileReplacing`), nor is
an `.olean`. */
constexpr int64_t stamp_settle_fine_min_ns = 50'000'000;
constexpr int64_t stamp_settle_ns = 2'000'000'000;

/* Whether the kernel stamps files of `statfs` type `fs_type` from its own clock in nanoseconds: EXT4_SUPER_MAGIC (also
ext2/ext3), XFS_SUPER_MAGIC, BTRFS_SUPER_MAGIC, TMPFS_MAGIC (<linux/magic.h>). */
bool fine_fs_type(uint64_t fs_type) {
    uint32_t t = static_cast<uint32_t>(fs_type);
    return t == 0xEF53u || t == 0x58465342u || t == 0x9123683Eu || t == 0x01021994u;
}

/* Whether a stamp whose status-change time has nanosecond field `ctime_nsec` and lay `age_ns` before its read began
stands for the file's bytes, on a file system of `statfs` type `fs_type` (`statfs_ok`: `statfs` succeeded) whose
timestamp clock advances every `tick_ns` (not positive: unknown). */
bool stamp_settled(bool statfs_ok, uint64_t fs_type, uint64_t ctime_nsec, int64_t tick_ns, int64_t age_ns) {
    bool fine = statfs_ok && ctime_nsec != 0 && tick_ns > 0 && fine_fs_type(fs_type);
    // `tick_ns` is capped so that the product cannot overflow; a capped bound exceeds the general one anyway.
    int64_t bound = fine ? std::max(stamp_settle_fine_min_ns, 4 * std::min(tick_ns, stamp_settle_ns)) : stamp_settle_ns;
    return age_ns > bound;
}

#if !defined(LEAN_WINDOWS)
/* How often the clock Linux stamps files from advances (`stamp_settled`), or 0 if unknown. */
int64_t coarse_tick_ns() {
#if defined(__linux__)
    static int64_t const tick = [] {
        struct timespec r;
        if (clock_getres(CLOCK_REALTIME_COARSE, &r) != 0) return int64_t(0);
        return static_cast<int64_t>(r.tv_sec) * 1'000'000'000 + static_cast<int64_t>(r.tv_nsec);
    }();
    return tick;
#else
    return 0;
#endif
}

/* Whether `after`, the stamp of the open file `fd` taken after reading it, stands for the bytes read, if the realtime
clock read `start` before the read's first `fstat` (`stamp_settled`). */
bool stamp_stands(int fd, struct timespec const & start, uint64_t const (&after)[stamp_fields]) {
    bool statfs_ok = false;
    uint64_t fs_type = 0;
#if defined(__linux__)
    struct statfs sf;
    if (fstatfs(fd, &sf) == 0) {
        statfs_ok = true;
        fs_type = static_cast<uint64_t>(static_cast<uint32_t>(sf.f_type));
    }
#else
    (void)fd;
#endif
    // Clamped so that the product cannot overflow; every age beyond 10 s gives the same result.
    int64_t sec = std::max<int64_t>(-10, std::min<int64_t>(10,
        static_cast<int64_t>(start.tv_sec) - static_cast<int64_t>(after[5])));
    int64_t age_ns = sec * 1'000'000'000 + (static_cast<int64_t>(start.tv_nsec) - static_cast<int64_t>(after[6]));
    return stamp_settled(statfs_ok, fs_type, after[6], coarse_tick_ns(), age_ns);
}
#endif
}

/* `Lean.ModuleUsage.stampSettled`: `stamp_settled`, for tests of the rule (`Int64` crosses the ABI as `uint64_t`). */
extern "C" LEAN_EXPORT uint8_t lean_usage_stamp_settled(uint8_t statfs_ok, uint64_t fs_type, uint64_t ctime_nsec,
        uint64_t tick_ns, uint64_t age_ns) {
    return stamp_settled(statfs_ok != 0, fs_type, ctime_nsec, static_cast<int64_t>(tick_ns),
        static_cast<int64_t>(age_ns));
}

/* The XXH3-128 hash of a file's bytes (`Lean.ModuleUsage.fileDigest`). Lake keeps these across processes: a change to
this hash must change `Lake.DigestLog.magic`. */
extern "C" LEAN_EXPORT obj_res lean_usage_file_digest(b_obj_arg path) {
    obj_res err;
    FILE * f = open_for_digest(path, err);
    if (f == nullptr) return err;
    object * d = digest_stream(f);
    int e = d == nullptr ? errno : 0;
    lean_io_record_read_closed(f);
    fclose(f);
    if (d == nullptr) return io_result_mk_error(decode_io_error(e, path));
    return io_result_mk_ok(d);
}

/* `Lean.ModuleUsage.fileDigestOfBytes`: `fileDigest` of a file whose bytes are `bytes` (XXH3-128 hashed in one call;
`digest_stream`'s chunked updates give the same hash). */
extern "C" LEAN_EXPORT obj_res lean_usage_file_bytes_digest(b_obj_arg bytes) {
    XXH128_hash_t h = XXH3_128bits(lean_sarray_cptr(bytes), lean_sarray_size(bytes));
    object * r = lean_alloc_ctor(0, 0, 2 * sizeof(uint64_t));
    lean_ctor_set_uint64(r, 0, h.high64);
    lean_ctor_set_uint64(r, sizeof(uint64_t), h.low64);
    return r;
}

/* `Lean.ModuleUsage.monoNow`: CLOCK_MONOTONIC, in nanoseconds (`std::chrono::steady_clock` off POSIX). */
extern "C" LEAN_EXPORT uint64_t lean_usage_mono_now() {
#if defined(LEAN_WINDOWS)
    auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    return static_cast<uint64_t>(ns);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<uint64_t>(ts.tv_sec) * 1000000000u + static_cast<uint64_t>(ts.tv_nsec);
#endif
}

/* `Lean.ModuleUsage.ObservedAt`: a `monoNow` reading, only ever raised (`lean_usage_observed_raise`), with the release
and acquire order that lets a reader of a raised value rely on what the raiser did before raising it. */
namespace {
struct observed_at {
    std::atomic<uint64_t> m_value{0};
};
void observed_at_finalize(void * p) { delete static_cast<observed_at *>(p); }
void observed_at_foreach(void *, b_obj_arg) {}
lean_external_class * observed_at_class() {
    static lean_external_class * c = lean_register_external_class(observed_at_finalize, observed_at_foreach);
    return c;
}
std::atomic<uint64_t> & observed_value(b_obj_arg o) {
    return static_cast<observed_at *>(lean_get_external_data(o))->m_value;
}
}

/* `Lean.ModuleUsage.ObservedAt.new`: a new reading of 0, which no `ObservedAt.after` accepts. */
extern "C" LEAN_EXPORT obj_res lean_usage_observed_new() {
    return lean_alloc_external(observed_at_class(), new observed_at());
}

/* `Lean.ModuleUsage.ObservedAt.raise`: sets the reading to `t` if it is below `t`, with a release store. */
extern "C" LEAN_EXPORT obj_res lean_usage_observed_raise(b_obj_arg o, uint64_t t) {
    std::atomic<uint64_t> & v = observed_value(o);
    uint64_t cur = v.load(std::memory_order_relaxed);
    while (cur < t && !v.compare_exchange_weak(cur, t, std::memory_order_release, std::memory_order_relaxed)) {
    }
    return box(0);
}

/* `Lean.ModuleUsage.ObservedAt.after`: whether the reading, loaded with acquire order, is strictly greater than `t0`. */
extern "C" LEAN_EXPORT uint8_t lean_usage_observed_after(b_obj_arg o, uint64_t t0) {
    return observed_value(o).load(std::memory_order_acquire) > t0;
}

/* `Lean.ModuleUsage.releaseThreadMemory`: with mimalloc, `mi_collect(true)`: the calling thread's empty pages back to
the process, and the process's free pages back to the system. */
extern "C" LEAN_EXPORT obj_res lean_usage_release_thread_memory() {
#ifdef LEAN_MIMALLOC
    mi_collect(true);
#endif
    return box(0);
}

/* `Lean.ModuleUsage.fileStamp`: the stamp of the file at `path` (following symbolic links, as `open` does). */
extern "C" LEAN_EXPORT obj_res lean_usage_file_stamp(b_obj_arg path) {
#if defined(LEAN_WINDOWS)
    return io_result_mk_ok(mk_option_none());
#else
    char const * fname = string_cstr(path);
    struct stat st;
    if (strlen(fname) != lean_string_size(path) - 1) return io_result_mk_ok(mk_option_none());
    lean_io_record_path(fname, "stamp");
    if (stat(fname, &st) != 0) return io_result_mk_ok(mk_option_none());
    uint64_t s[stamp_fields];
    stamp_of(st, s);
    return io_result_mk_ok(mk_option_some(mk_stamp(s)));
#endif
}

/* `Lean.ModuleUsage.fileMode`: the permission bits (`st_mode & 07777`) of the file at `path`, following symbolic links
as `chmod` does. */
extern "C" LEAN_EXPORT obj_res lean_usage_file_mode(b_obj_arg path) {
#if defined(LEAN_WINDOWS)
    return io_result_mk_ok(mk_option_none());
#else
    char const * fname = string_cstr(path);
    struct stat st;
    if (strlen(fname) != lean_string_size(path) - 1) return io_result_mk_ok(mk_option_none());
    lean_io_record_path(fname, "stamp");
    if (stat(fname, &st) != 0) return io_result_mk_ok(mk_option_none());
    return io_result_mk_ok(mk_option_some(lean_box_uint32(static_cast<uint32_t>(st.st_mode & 07777))));
#endif
}

/* `Lean.ModuleUsage.stampsFine`: whether the file system holding `path` is one whose stamps `stamp_settled` judges by
its fine rule (`fine_fs_type`, with a known timestamp tick). Such a file system's kernel sets a file's status-change
time from its own clock at every change, so a stamp with a nonzero nanosecond field that stood when it was taken
stands for the same bytes in a later process. The digest log of Lake keeps only these (`DigestLog`). Keep in step
with `stamp_settled`. */
extern "C" LEAN_EXPORT obj_res lean_usage_stamps_fine(b_obj_arg path) {
#if defined(__linux__)
    char const * fname = string_cstr(path);
    struct statfs sf;
    if (strlen(fname) != lean_string_size(path) - 1) return io_result_mk_ok(box(0));
    lean_io_record_path(fname, "statfs");
    if (statfs(fname, &sf) != 0) return io_result_mk_ok(box(0));
    bool fine = coarse_tick_ns() > 0 && fine_fs_type(static_cast<uint64_t>(static_cast<uint32_t>(sf.f_type)));
    return io_result_mk_ok(box(fine ? 1 : 0));
#else
    return io_result_mk_ok(box(0));
#endif
}

/* `Lean.ModuleUsage.fileDigestStamped`: the file's digest, with the stamp of the file it read if the stamp stands for
those bytes: the descriptor's stamp is the same before and after the read, and its status-change time lies far enough
before the realtime clock read just before the first `fstat` (`stamp_settled`) that every later change of the file
shows in the second. */
extern "C" LEAN_EXPORT obj_res lean_usage_file_digest_stamped(b_obj_arg path) {
    obj_res err;
    FILE * f = open_for_digest(path, err);
    if (f == nullptr) return err;
    object * stamp = mk_option_none();
#if !defined(LEAN_WINDOWS)
    // The result holds the file's stamp (device, inode, size, times, kind), which no key determines: a `stamp` of it,
    // beside the `digest` of the bytes it read
    lean_io_record_fd(string_cstr(path), "stamp", fileno(f), 0);
    struct timespec start;
    struct stat st;
    uint64_t before[stamp_fields];
    bool have_before = clock_gettime(CLOCK_REALTIME, &start) == 0 && fstat(fileno(f), &st) == 0;
    if (have_before) stamp_of(st, before);
#endif
    object * d = digest_stream(f);
    int e = d == nullptr ? errno : 0;
#if !defined(LEAN_WINDOWS)
    if (d != nullptr && have_before && fstat(fileno(f), &st) == 0) {
        uint64_t after[stamp_fields];
        stamp_of(st, after);
        bool same = true;
        for (unsigned i = 0; i < stamp_fields; i++) same = same && before[i] == after[i];
        if (same && stamp_stands(fileno(f), start, after)) stamp = mk_option_some(mk_stamp(after));
    }
#endif
    lean_io_record_read_closed(f);
    fclose(f);
    if (d == nullptr) return io_result_mk_error(decode_io_error(e, path));
    object * r = lean_alloc_ctor(0, 2, 0);
    lean_ctor_set(r, 0, d);
    lean_ctor_set(r, 1, stamp);
    return io_result_mk_ok(r);
}

/* The largest file `lean_usage_read_file_stamped` reads, so that a damaged sidecar cannot make Lake allocate without
bound. The `.usage` of a module whose closure has about 4,900 workspace modules is about 3 MB. */
constexpr size_t max_stamped_read = size_t(256) << 20;

static obj_res too_large_error() {
    return io_result_mk_error("larger than " + std::to_string(max_stamped_read) + " bytes");
}

/* `Lean.ModuleUsage.readFileStamped`: the file's bytes, with the stamp of the file they were read from if it stands
for them, as `lean_usage_file_digest_stamped` decides it (the realtime clock is read before the first `fstat`). Fails
for a file larger than `max_stamped_read`. */
extern "C" LEAN_EXPORT obj_res lean_usage_read_file_stamped(b_obj_arg path) {
    obj_res err;
    FILE * f = open_for_digest(path, err);
    if (f == nullptr) return err;
    object * stamp = mk_option_none();
    size_t expected = 0;
#if !defined(LEAN_WINDOWS)
    // The result holds the file's stamp, which no key determines: a `stamp` of it, beside the `digest` of its bytes
    lean_io_record_fd(string_cstr(path), "stamp", fileno(f), 0);
    struct timespec start;
    struct stat st;
    uint64_t before[stamp_fields];
    bool have_before = clock_gettime(CLOCK_REALTIME, &start) == 0 && fstat(fileno(f), &st) == 0;
    if (have_before) {
        stamp_of(st, before);
        expected = static_cast<size_t>(st.st_size);
    }
    if (expected > max_stamped_read) {
        lean_io_record_read_closed(f);
        fclose(f);
        return too_large_error();
    }
#endif
    // One byte beyond the expected size, so that a file of that size is read to its end without growing the array.
    object * bytes = lean_alloc_sarray(1, 0, expected + 1);
    size_t size = 0;
    for (;;) {
        size_t cap = lean_sarray_capacity(bytes);
        if (size == cap) {
            if (cap > max_stamped_read) {
                lean_io_record_read_closed(f);
                fclose(f);
                lean_dec(bytes);
                return too_large_error();
            }
            object * grown = lean_alloc_sarray(1, size, 2 * cap);
            memcpy(lean_sarray_cptr(grown), lean_sarray_cptr(bytes), size);
            lean_dec(bytes);
            bytes = grown;
            cap *= 2;
        }
        size_t want = cap - size;
        size_t got = fread(lean_sarray_cptr(bytes) + size, 1, want, f);
        lean_io_record_read_bytes(f, lean_sarray_cptr(bytes) + size, got);
        size += got;
        if (got < want) break;
    }
    if (ferror(f)) {
        int e = errno;
        lean_io_record_read_closed(f);
        fclose(f);
        lean_dec(bytes);
        return io_result_mk_error(decode_io_error(e, path));
    }
    lean_sarray_set_size(bytes, size);
#if !defined(LEAN_WINDOWS)
    if (have_before && fstat(fileno(f), &st) == 0) {
        uint64_t after[stamp_fields];
        stamp_of(st, after);
        bool same = true;
        for (unsigned i = 0; i < stamp_fields; i++) same = same && before[i] == after[i];
        if (same && stamp_stands(fileno(f), start, after)) stamp = mk_option_some(mk_stamp(after));
    }
#endif
    lean_io_record_read_closed(f);
    fclose(f);
    object * r = lean_alloc_ctor(0, 2, 0);
    lean_ctor_set(r, 0, bytes);
    lean_ctor_set(r, 1, stamp);
    return io_result_mk_ok(r);
}

/* The metavariable-context lookups the core exports for `instantiate_mvars.cpp` (src/Lean/MetavarContext.lean), which
take their arguments owned. */
extern "C" object * lean_get_mvar_assignment(obj_arg mctx, obj_arg mid);
extern "C" object * lean_get_delayed_mvar_assignment(obj_arg mctx, obj_arg mid);
extern "C" object * lean_delayed_mvar_assignment_mvar_id_pending(obj_arg d);

namespace {
/* An open-addressing set of object pointers that empties in constant time: a slot holds a pointer only for the
generation it was filled in. */
class ptr_set {
    struct slot { object * m_ptr; uint64_t m_gen; };
    std::vector<slot> m_slots;
    size_t            m_size = 0;
    uint64_t          m_gen = 1;
    unsigned          m_shift;
    size_t index(object * k) const {
        return ptr_index(k, m_shift);
    }
    bool live(slot const & s) const { return s.m_gen == m_gen; }
    void place(object * k) {
        size_t mask = m_slots.size() - 1;
        size_t i = index(k);
        while (live(m_slots[i])) i = (i + 1) & mask;
        m_slots[i] = slot{k, m_gen};
    }
public:
    explicit ptr_set(unsigned log_size = 6):m_slots(size_t(1) << log_size, slot{nullptr, 0}), m_shift(64 - log_size) {}
    /* Adds `k`; returns whether it was absent. */
    bool insert(object * k) {
        size_t mask = m_slots.size() - 1;
        size_t i = index(k);
        for (; live(m_slots[i]); i = (i + 1) & mask)
            if (m_slots[i].m_ptr == k) return false;
        m_slots[i] = slot{k, m_gen};
        if (2 * ++m_size > m_slots.size()) {
            std::vector<slot> old(m_slots.size() * 2, slot{nullptr, 0});
            old.swap(m_slots);
            m_shift--;
            for (slot const & s : old)
                if (s.m_gen == m_gen) place(s.m_ptr);
        }
        return true;
    }
    void clear() { m_gen++; m_size = 0; }
};

/* `Lean.ModuleUsage.ConstWalker`, and `Lean.exprConsts` without a metavariable context. Every expression and name it
records is reachable from the terms the caller holds for the whole walk (for `usedFromInfoTrees`, which takes them
borrowed (`@&`), the info trees: their terms and the assignments of their metavariable contexts; for `reachedByRefs`,
the imported constants of its `env`; for `exprConsts`, its borrowed argument), so pointers stay valid and distinct
without references. */
class const_walker {
    ptr_set                m_closed;    // visited subterms without metavariables
    ptr_set                m_opened;    // visited subterms with metavariables, under `m_mctx`
    ptr_set                m_seen;      // the name objects in `m_names`
    std::vector<object *>  m_names;
    std::vector<object *>  m_todo;
    size_t                 m_visited = 0;   // subterms visited by all walks
    object *               m_mctx = nullptr;  // held, so that its address is not reused while it is compared

    void use(name const & n) {
        if (m_seen.insert(n.raw())) m_names.push_back(n.raw());
    }

    /* Pushes `m`'s assignment, or that of the pending metavariable of its delayed assignment, recursively. The context
    holds every value and metavariable read here, so they stay valid after the lookup results are released. */
    void push_mvar(object * m) {
        while (true) {
            lean_inc(m_mctx); lean_inc(m);
            object * v = lean_get_mvar_assignment(m_mctx, m);
            if (!lean_is_scalar(v)) {
                m_todo.push_back(lean_ctor_get(v, 0));
                lean_dec(v);
                return;
            }
            lean_inc(m_mctx); lean_inc(m);
            object * d = lean_get_delayed_mvar_assignment(m_mctx, m);
            if (lean_is_scalar(d)) return;
            object * da = lean_ctor_get(d, 0);
            lean_inc(da);
            lean_dec(d);
            object * p = lean_delayed_mvar_assignment_mvar_id_pending(da);
            m = p;
            lean_dec(p);
        }
    }

public:
    ~const_walker() { if (m_mctx) lean_dec(m_mctx); }

    /* Visits `root`'s subterms not visited yet: `const` and `proj` nodes add their names, and metavariables their
    assignments under `m_mctx`, if set. Returns `false`, having stopped, if `m_visited` reaches `limit` while subterms
    are left to look at. */
    bool walk(b_obj_arg root, size_t limit = SIZE_MAX) {
        m_todo.push_back(root);
        while (!m_todo.empty()) {
            if (m_visited >= limit) {
                m_todo.clear();
                return false;
            }
            object * o = m_todo.back();
            m_todo.pop_back();
            expr const & e = TO_REF(expr, o);
            if (!(has_mvar(e) ? m_opened : m_closed).insert(o)) continue;
            m_visited++;
            switch (e.kind()) {
            case expr_kind::Lambda: case expr_kind::Pi:
                m_todo.push_back(binding_body(e).raw()); m_todo.push_back(binding_domain(e).raw()); break;
            case expr_kind::Let:
                m_todo.push_back(let_body(e).raw()); m_todo.push_back(let_value(e).raw());
                m_todo.push_back(let_type(e).raw()); break;
            case expr_kind::App:    m_todo.push_back(app_arg(e).raw()); m_todo.push_back(app_fn(e).raw()); break;
            case expr_kind::MData:  m_todo.push_back(mdata_expr(e).raw()); break;
            case expr_kind::Proj:   use(proj_sname(e)); m_todo.push_back(proj_expr(e).raw()); break;
            case expr_kind::Const:  use(const_name(e)); break;
            case expr_kind::MVar:   if (m_mctx) push_mvar(mvar_name(e).raw()); break;
            default: break;
            }
        }
        return true;
    }

    /* `walk` under `mctx`: the subterms with metavariables visited under another context are visited again. */
    void walk(b_obj_arg mctx, b_obj_arg root) {
        if (mctx != m_mctx) {
            m_opened.clear();
            lean_inc(mctx);
            if (m_mctx) lean_dec(m_mctx);
            m_mctx = mctx;
        }
        walk(root);
    }

    /* The names met, from position `start` of the order they were met in on. */
    object * names(size_t start = 0) const {
        size_t n = start < m_names.size() ? m_names.size() - start : 0;
        object * r = lean_alloc_array(n, n);
        for (size_t i = 0; i < n; i++) {
            lean_inc(m_names[start + i]);
            lean_array_set_core(r, i, m_names[start + i]);
        }
        return r;
    }
};

void const_walker_finalize(void * p) { delete static_cast<const_walker *>(p); }
void const_walker_foreach(void *, b_obj_arg) {}

external_object_class * get_const_walker_class() {
    static external_object_class * c = lean_register_external_class(const_walker_finalize, const_walker_foreach);
    return c;
}

const_walker & to_const_walker(b_obj_arg o) { return *static_cast<const_walker *>(lean_get_external_data(o)); }
}

// `BaseIO` externs take no world token and return their value directly.
extern "C" LEAN_EXPORT obj_res lean_usage_const_walker_new() {
    return lean_alloc_external(get_const_walker_class(), new const_walker());
}

extern "C" LEAN_EXPORT obj_res lean_usage_const_walker_walk(b_obj_arg w, b_obj_arg mctx, b_obj_arg e) {
    to_const_walker(w).walk(mctx, e);
    return box(0);
}

extern "C" LEAN_EXPORT obj_res lean_usage_const_walker_names_from(b_obj_arg w, b_obj_arg start) {
    return to_const_walker(w).names(lean_usize_of_nat(start));
}

/* `Lean.exprConsts`: without a metavariable context, metavariables are not followed, as in `Expr.foldConsts`. */
extern "C" LEAN_EXPORT obj_res lean_usage_expr_consts(b_obj_arg e) {
    const_walker w;
    w.walk(e);
    return w.names();
}

namespace {
/* `LEAN_USAGE_HEAP_COMPILE_HEAP_TEST=1`, a test switch read once at startup (`src/runtime/mimalloc.cpp` reads it too):
the recorders make the fault the heartbeat comparison (LINUX-2693's heartbeat-equality case, LINUX-4034's c-heartbeats)
exists to catch, the one the recorders before LINUX-2693's heartbeat fix made. They allocate on the compile's own heap
(`lean_usage_heap_enter` stays in it); keep the compile's own objects by reference instead of copies
(`keepable_as_is`); keep, for each recorded read, a cell on that heap with a reference to the object read and to the
value the hook returns to its reader (`compile_heap_keep`); and the tree recorder holds a reference to each node, child
and children array of a query until the query ends (`tree_hold`). A kept reference blocks Lean's reuse of a unique cell
(the reader of a returned value then allocates a new one) and keeps an object alive past the point a compile without
recording frees it, so the compile allocates, and counts, differently with recording on. With recording off the switch
changes nothing. */
static bool const g_compile_heap_test = [] {
    char const * v = std::getenv("LEAN_USAGE_HEAP_COMPILE_HEAP_TEST");
    return v != nullptr && v[0] == '1' && v[1] == 0;
}();

/* What a usage recorder keeps of an object: never the compile's own object, which a reference would keep alive past
the point where a compile without recording frees it, but `o` itself when it is a scalar, persistent (a compacted
region's or an initializer's, whose reference count never changes) or already the recorder heap's, and else a copy in
the recorder heap (`lean_usage_heap_enter`), uncounted. So the compile's heap hands out the same blocks in the same
order with recording on and off, and the heartbeats that address-keyed caches and hash maps make it count are the
same (LINUX-4034's c-heartbeats). The copy shares the persistent and recorder-heap parts of `o`, and the sharing
within it. A closure, thunk, task, reference or external object is kept by reference: no recorder keeps one. Under
`g_compile_heap_test` every object is kept as it is, by reference. */
bool keepable_as_is(object * o) {
    return g_compile_heap_test || lean_is_scalar(o) || lean_is_persistent(o) || lean_usage_heap_owns(o);
}
object * usage_copy(object * o, std::unordered_map<object *, object *> & done) {
    if (keepable_as_is(o)) { lean_inc(o); return o; }
    auto it = done.find(o);
    if (it != done.end()) { lean_inc(it->second); return it->second; }
    object * r;
    switch (lean_ptr_tag(o)) {
    case LeanArray: {
        size_t n = lean_array_size(o);
        r = lean_alloc_array(n, n);
        for (size_t i = 0; i < n; i++) lean_array_set_core(r, i, usage_copy(lean_array_get_core(o, i), done));
        break;
    }
    case LeanScalarArray: {
        size_t esz = lean_sarray_elem_size(o), n = lean_sarray_size(o);
        r = lean_alloc_sarray(esz, n, n);
        memcpy(lean_sarray_cptr(r), lean_sarray_cptr(o), esz * n);
        break;
    }
    case LeanString:
        r = lean_mk_string_unchecked(lean_string_cstr(o), lean_string_size(o) - 1, lean_string_len(o));
        break;
    case LeanMPZ:
        r = alloc_mpz(mpz_value(o));
        break;
    default:
        if (!lean_is_ctor(o)) { lean_inc(o); return o; }
        unsigned n = lean_ctor_num_objs(o);
        size_t ssz = lean_object_byte_size(o) - sizeof(lean_ctor_object) - n * sizeof(void *);
        r = lean_alloc_ctor(lean_ptr_tag(o), n, ssz);
        for (unsigned i = 0; i < n; i++) lean_ctor_set(r, i, usage_copy(lean_ctor_get(o, i), done));
        memcpy(lean_ctor_scalar_cptr(r), lean_ctor_scalar_cptr(o), ssz);
    }
    done.emplace(o, r);
    return r;
}
}

/* `o` (borrowed) as a recorder may keep it, owned (`usage_copy`). */
object * usage_keep(b_obj_arg o) {
    if (keepable_as_is(o)) { lean_inc(o); return o; }
    uint64_t heartbeats = get_num_heartbeats();
    lean_usage_heap_enter();
    std::unordered_map<object *, object *> done;
    object * r = usage_copy(o, done);
    lean_usage_heap_leave();
    set_heartbeats(heartbeats);
    return r;
}

/* `Lean.usageKeep`: `usage_keep` for the recorders written in Lean, which call it in the recorder heap. */
extern "C" LEAN_EXPORT obj_res lean_usage_keep(b_obj_arg o) {
    return usage_keep(o);
}

/* `Lean.usageHeapEnter` and `Lean.usageHeapLeave`: the recorder heap for a recorder written in Lean. */
extern "C" LEAN_EXPORT obj_res lean_usage_heap_enter_io() {
    lean_usage_heap_enter();
    return box(0);
}
extern "C" LEAN_EXPORT obj_res lean_usage_heap_leave_io() {
    lean_usage_heap_leave();
    return box(0);
}

/* The plant of the heartbeat-equality case (LINUX-2693's c-seal, LINUX-4034's c-heartbeats): with
`LEAN_USAGE_HB_PLANT=1` in the environment, read once at startup, every recorded read allocates one counted object
more, as a recorder that worked on the compile's own heap and counted it would, so the exact rule must fail. */
static bool const g_hb_plant = [] {
    char const * v = std::getenv("LEAN_USAGE_HB_PLANT");
    return v != nullptr && v[0] == '1' && v[1] == 0;
}();
static inline void hb_plant() {
    if (LEAN_UNLIKELY(g_hb_plant)) lean_dec_ref(lean_alloc_ctor(0, 0, sizeof(uint64_t)));
}

/* Under `g_compile_heap_test`: keeps `o`, an object a recorded read named or the value its hook returns to the reader,
in a list cell allocated on the compile's heap, uncounted, and keeps the list. A returned value the reader would take
apart and reuse is then shared, so the reader allocates new cells and counts them; the kept cells also give the
compile's later objects other blocks. */
static void compile_heap_keep(b_obj_arg o) {
    if (LEAN_LIKELY(!g_compile_heap_test)) return;
    static thread_local object * kept = nullptr;
    uint64_t heartbeats = get_num_heartbeats();
    lean_inc(o);
    object * c = lean_alloc_ctor(1, 2, 0);
    lean_ctor_set(c, 0, o);
    lean_ctor_set(c, 1, kept ? kept : lean_box(0));
    kept = c;
    set_heartbeats(heartbeats);
}

namespace {
/* A set of names, each kept as a recorder keeps an object (`usage_keep`), with open addressing on `Name.hash`: a probe
compares the pointer, then the stored hash, and only then the names. */
class resolved_set {
    struct slot { object * m_name; uint64_t m_hash; };
    slot * m_slots;
    size_t m_mask;
    size_t m_size = 0;
    void grow() {
        size_t n = m_mask + 1;
        // the new table first: on a failed allocation the set keeps the one it has
        slot * fresh = new slot[2 * n]();
        slot * old = m_slots;
        m_mask = 2 * n - 1;
        m_slots = fresh;
        for (size_t i = 0; i < n; i++)
            if (old[i].m_name) {
                size_t j = old[i].m_hash & m_mask;
                while (m_slots[j].m_name) j = (j + 1) & m_mask;
                m_slots[j] = old[i];
            }
        delete[] old;
    }
public:
    // Small at first: each thread that resolves a name makes one, and most see few names.
    resolved_set(): m_slots(new slot[64]()), m_mask(63) {}
    resolved_set(resolved_set const &) = delete;
    ~resolved_set() {
        for (size_t i = 0; i <= m_mask; i++) if (m_slots[i].m_name) lean_dec(m_slots[i].m_name);
        delete[] m_slots;
    }
    template<typename F> void for_each(F const & f) const {
        for (size_t i = 0; i <= m_mask; ++i) if (m_slots[i].m_name) f(m_slots[i].m_name);
    }
    bool contains(b_obj_arg n) const {
        uint64_t h = lean_name_hash(n);
        for (size_t i = h & m_mask; m_slots[i].m_name; i = (i + 1) & m_mask)
            if (m_slots[i].m_hash == h && lean_name_eq(m_slots[i].m_name, n)) return true;
        return false;
    }
    /* Adds `n` unless the set holds an equal name; returns what the set keeps for it (`usage_keep`) if it did, else
    null. */
    object * insert_kept(b_obj_arg n) {
        uint64_t h = lean_name_hash(n);
        size_t i = h & m_mask;
        while (object * o = m_slots[i].m_name) {
            if (o == n || (m_slots[i].m_hash == h && lean_name_eq(o, n))) return nullptr;
            i = (i + 1) & m_mask;
        }
        object * k = usage_keep(n);
        m_slots[i] = {k, h};
        if (2 * ++m_size > m_mask) grow();
        return k;
    }
    bool insert(b_obj_arg n) { return insert_kept(n) != nullptr; }
    /* What the set keeps for a name equal to `n`, or null. */
    object * find(b_obj_arg n) const {
        uint64_t h = lean_name_hash(n);
        for (size_t i = h & m_mask; m_slots[i].m_name; i = (i + 1) & m_mask)
            if (m_slots[i].m_name == n || (m_slots[i].m_hash == h && lean_name_eq(m_slots[i].m_name, n)))
                return m_slots[i].m_name;
        return nullptr;
    }
    void clear() {
        for (size_t i = 0; i <= m_mask; i++)
            if (m_slots[i].m_name) { lean_dec(m_slots[i].m_name); m_slots[i] = {nullptr, 0}; }
        m_size = 0;
    }
    /* The names, as a new array. */
    object * to_array() const {
        object * r = lean_alloc_array(m_size, m_size);
        size_t k = 0;
        for (size_t i = 0; i <= m_mask; i++)
            if (object * o = m_slots[i].m_name) { lean_inc(o); lean_array_set_core(r, k++, o); }
        return r;
    }
};

/* A per-thread, direct-mapped cache of objects, each held by a reference so that no other object can take a cached
address: a hit is the same object, found by one pointer compare. It holds only objects a recorder may keep as they
are (`keepable_as_is`): a reference to one of the compile's own objects would keep it alive. Its users store only a
name the same thread's set already holds, which no set ever drops, or an extension whose `g_digested` answer is final,
so a hit skips only work whose outcome is known, and a first sighting still takes the path to the process-wide set. */
class ptr_cache {
    static constexpr unsigned bits = 10;
    object * m_slots[size_t(1) << bits] = {};
    static size_t index(b_obj_arg o) { return ptr_index(o, 64 - bits); }
public:
    ptr_cache() = default;
    ptr_cache(ptr_cache const &) = delete;
    ~ptr_cache() { for (object * o : m_slots) if (o) lean_dec(o); }
    bool contains(b_obj_arg o) const { return m_slots[index(o)] == o; }
    void store(b_obj_arg o) {
        if (!keepable_as_is(o)) return;
        object *& s = m_slots[index(o)];
        object * old = s;
        lean_inc(o);
        s = o;
        if (old) lean_dec(old);
    }
    void clear() { for (object *& o : m_slots) if (o) { lean_dec(o); o = nullptr; } }
};

struct cached_names {
    resolved_set names;
    ptr_cache    cache;
    /* As `names.insert_kept(n)`, but a hit in `cache` skips the probe. */
    object * insert_kept(b_obj_arg n) {
        if (cache.contains(n)) return nullptr;
        object * k = names.insert_kept(n);
        cache.store(n);
        return k;
    }
    void clear() { names.clear(); cache.clear(); }
};

/* The command the calling thread's recorded reads are attributed to (`Lean.usageCommand`): 0 while the thread runs
no command's work, 1 for the compile's work outside its commands (its header and its outputs), `k + 2` for command `k`
of the module. Set by the frontend and carried into the tasks a command spawns (`Lean.withUsageCommand`). */
LEAN_THREAD_VALUE(uint64_t, g_usage_command, 0);

/* A thread's record of what it has recorded for its current command (`g_usage_command`), emptied when that command
changes, so that a read is recorded once per command and thread. */
template<typename T> struct per_command {
    uint64_t cmd = 0;
    T value;
    T & get() {
        if (cmd != g_usage_command) { value.clear(); cmd = g_usage_command; }
        return value;
    }
};

/* What `lean_usage_attributed_reads` hands out: each read a thread recorded for the first time in its current command,
with that command. `a` and `b` are kept names (`usage_keep`), `b` null when the read has one key or none. */
struct attributed_read { uint64_t cmd; uint8_t kind; object * a; object * b; };
static std::vector<attributed_read> * g_attributed = new std::vector<attributed_read>();
static mutex g_attributed_mutex;

/* The kinds of attributed reads, one per recorder (`Lean.AttributedRead`). */
enum attributed_kind : uint8_t {
    read_found = 1, read_resolved, read_decl, read_module, read_scope, read_state, read_instance, read_header,
    read_body, read_found_all, read_all_resolved, read_module_member, read_module_list, read_module_idx,
    read_module_order, read_toolchain_info, read_modules_under_ir, read_found_public, read_found_private,
    read_found_provider, read_resolved_public, read_resolved_private, read_import_all_modules, read_tree_keyed,
    read_modules_under_list
};

void note_attributed(uint8_t kind, object * a, object * b) {
    if (a) { lean_mark_mt(a); lean_inc(a); }
    if (b) { lean_mark_mt(b); lean_inc(b); }
    lock_guard<mutex> lock(g_attributed_mutex);
    g_attributed->push_back({g_usage_command, kind, a, b});
}

/* A thread's flags reads (`read_found_all` and the like) recorded for its current command, one bit per kind. */
struct flag_bits {
    uint32_t bits = 0;
    void clear() { bits = 0; }
};
MK_THREAD_LOCAL_GET_DEF(per_command<flag_bits>, get_seen_flags_cmd);
/* Records a read of kind `kind`, which has no key, once per command and thread. */
void note_flag(uint8_t kind) {
    uint32_t & bits = get_seen_flags_cmd().get().bits;
    if (bits & (uint32_t(1) << kind)) return;
    bits |= uint32_t(1) << kind;
    note_attributed(kind, nullptr, nullptr);
}
}

/* The names whose defining module was looked up while usage recording is on (`Lean.noteResolved`). Each thread keeps
the names it has seen behind a `ptr_cache` of the name objects it saw, so a repeated lookup costs one pointer compare,
or one probe of a set only that thread touches; a name's first sighting in a thread goes to the process-wide set, which
keeps it marked multi-threaded. */
/* Switched on with usage recording (`Lean.enableUsageRecording`) and never off. Not static: the IR interpreter reads it
to tell whether a declaration it resolves can still be recorded as used (`ir_interpreter.cpp`, `usage_recording_on`). */
atomic<bool> g_resolved_on(false);
static atomic<bool> g_all_resolved(false);
static mutex g_resolved_mutex;
// Never freed, like the runtime's other process-wide name tables: no destructor runs on Lean objects at exit.
static resolved_set * g_resolved = new resolved_set();
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_resolved_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_resolved_public_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_resolved_private_cmd);

extern "C" LEAN_EXPORT obj_res lean_usage_enable_resolved() {
    g_resolved_on.store(true);
    return box(0);
}

/* Records that `n`'s defining module was looked up, as attributed kind `kind` (`read_resolved`, or one with its
selector), once per command and thread in `seen`. */
static obj_res note_resolved_as(uint8_t kind, cached_names & seen, b_obj_arg n, obj_arg x) {
    if (!atomic_load_explicit(&g_resolved_on, memory_order_relaxed)) return x;
    hb_plant();
    compile_heap_keep(n);
    compile_heap_keep(x);
    object * k = seen.insert_kept(n);
    if (!k) return x;
    note_attributed(kind, k, nullptr);
    lock_guard<mutex> lock(g_resolved_mutex);
    if (object * g = g_resolved->insert_kept(k)) lean_mark_mt(g);
    return x;
}

extern "C" LEAN_EXPORT obj_res lean_usage_note_resolved(b_obj_arg n, obj_arg x) {
    return note_resolved_as(read_resolved, get_seen_resolved_cmd().get(), n, x);
}

extern "C" LEAN_EXPORT obj_res lean_usage_note_all_resolved(obj_arg x) {
    if (atomic_load_explicit(&g_resolved_on, memory_order_relaxed)) {
        g_all_resolved.store(true);
        note_flag(read_all_resolved);
        compile_heap_keep(x);
    }
    return x;
}

extern "C" LEAN_EXPORT obj_res lean_usage_resolved_names() {
    lock_guard<mutex> lock(g_resolved_mutex);
    return g_resolved->to_array();
}

extern "C" LEAN_EXPORT uint8 lean_usage_all_resolved() {
    return g_all_resolved.load();
}

namespace {
static atomic<bool> g_reads_on(false);
static atomic<bool> g_found_all(false);
static mutex g_reads_mutex;
static resolved_set * g_found = new resolved_set();
static resolved_set * g_states = new resolved_set();
static resolved_set * g_instances = new resolved_set();
static resolved_set * g_headers = new resolved_set();
static resolved_set * g_digested = new resolved_set();
static atomic<bool> g_digested_ready(false);
// The extensions whose imported state `lean_usage_note_entries` records whether or not the module read holds entries
// of them (`Lean.usageEntriesMember`).
static resolved_set * g_entry_extensions = new resolved_set();
// The extensions registered without `Lean.usageEntriesMember` (`ImportReadPolicy.moduleEntries` false: a whole
// cross-module table, or the usage writer's own): `lean_usage_note_entries` records no other name it finds.
static resolved_set * g_entry_excluded = new resolved_set();
// `noteUsageState` kinds each persistent extension records, by extension index, with `Lean.usageEntriesMember`;
// set at registration.
static std::vector<uint8_t> * g_state_policies = new std::vector<uint8_t>();
// The name each persistent extension was registered with, by extension index (`lean_usage_register_extension`):
// `lean_usage_note_state` lets a read of index `i` stand for later reads of it in the thread only under that name.
// Registration is initialization-only; a reader loads an entry without the lock.
static constexpr size_t g_ext_names_capacity = size_t(1) << 16;
static std::atomic<object *> * g_ext_names = new std::atomic<object *>[g_ext_names_capacity]();
// The descriptor object registration made for each state index, by kind (0 `EnvExtension`, 1
// `PersistentEnvExtension`, 2 `ScopedEnvExtension`; `lean_usage_register_descriptor`), for
// `lean_usage_registered_descriptor`. Initialization-only, as `g_ext_names`.
static constexpr unsigned g_descriptor_kinds = 3;
static std::atomic<object *> * g_descriptors = new std::atomic<object *>[g_descriptor_kinds * g_ext_names_capacity]();
// The extensions whose descriptor a reader refused (`lean_usage_note_refused`).
static resolved_set * g_refused = new resolved_set();
// Whether each persistent extension, by extension index, was registered with `Lean.usageDeclKeyedMember`
// (`lean_usage_decl_keyed`). Initialization-only, as `g_ext_names`.
static std::atomic<uint8_t> * g_decl_keyed = new std::atomic<uint8_t>[g_ext_names_capacity]();
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_found_cmd);
cached_names & get_seen_found() { return get_seen_found_cmd().get(); }
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_found_public_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_found_private_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_found_provider_cmd);
/* The roots of the compile's imported-constants views (`Lean.noteConstViews`): a lookup through the public base's
serves selector `publicConst`, through the private base's `privateConst` (R6). Set once, by the compile's import, and
kept for the process, so that no other object can take either address. */
static std::atomic<object *> g_public_consts{nullptr};
static std::atomic<object *> g_private_consts{nullptr};
struct digested_answers {
    ptr_cache yes, no;
};
MK_THREAD_LOCAL_GET_DEF(digested_answers, get_digested_answers);
struct state_bits {
    std::vector<uint64_t> words;
    bool insert(size_t idx) {
        size_t word = idx / 64;
        if (word >= words.size()) words.resize(word + 1, 0);
        uint64_t bit = uint64_t(1) << (idx % 64);
        if (words[word] & bit) return false;
        words[word] |= bit;
        return true;
    }
    void clear() { words.clear(); }
};
MK_THREAD_LOCAL_GET_DEF(per_command<state_bits>, get_seen_states_cmd);
state_bits & get_seen_states() { return get_seen_states_cmd().get(); }
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_instances_cmd);
resolved_set & get_seen_instances() { return get_seen_instances_cmd().get(); }
// Constants whose value the kernel unfolded (`lean_usage_note_body_read`).
static resolved_set * g_body_reads = new resolved_set();
MK_THREAD_LOCAL_GET_DEF(per_command<cached_names>, get_seen_body_reads_cmd);
cached_names & get_seen_body_reads() { return get_seen_body_reads_cmd().get(); }
struct header_reads {
    resolved_set names;
    /* The element pointers of the last array traversed, all persistent (`keepable_as_is`), so equal pointers are the
    same names; empty when that array held any other. The array itself is not kept: a reference would keep one of the
    compile's own objects alive (`usage_keep`). */
    std::vector<object *> modules;
    void clear() { names.clear(); modules.clear(); }
};
MK_THREAD_LOCAL_GET_DEF(per_command<header_reads>, get_seen_headers_cmd);
header_reads & get_seen_headers() { return get_seen_headers_cmd().get(); }

struct read_pair {
    name ext, key;
    bool operator==(read_pair const & p) const { return ext == p.ext && key == p.key; }
};
struct read_pair_hash {
    size_t operator()(read_pair const & p) const { return p.ext.hash() * 31 + p.key.hash(); }
};
using read_pairs = std::unordered_set<read_pair, read_pair_hash>;
static read_pairs * g_decls = new read_pairs();
static read_pairs * g_modules = new read_pairs();
static read_pairs * g_scopes = new read_pairs();
MK_THREAD_LOCAL_GET_DEF(per_command<read_pairs>, get_seen_decls_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<read_pairs>, get_seen_modules_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<read_pairs>, get_seen_scopes_cmd);
read_pairs & get_seen_decls() { return get_seen_decls_cmd().get(); }
read_pairs & get_seen_modules() { return get_seen_modules_cmd().get(); }
read_pairs & get_seen_scopes() { return get_seen_scopes_cmd().get(); }

void note_all(resolved_set & all, b_obj_arg n) {
    lock_guard<mutex> lock(g_reads_mutex);
    if (object * k = all.insert_kept(n)) lean_mark_mt(k);
}
void note_single(uint8_t kind, resolved_set & seen, resolved_set & all, b_obj_arg n) {
    if (object * k = seen.insert_kept(n)) { note_attributed(kind, k, nullptr); note_all(all, k); }
}
void note_single(uint8_t kind, cached_names & seen, resolved_set & all, b_obj_arg n) {
    if (object * k = seen.insert_kept(n)) { note_attributed(kind, k, nullptr); note_all(all, k); }
}
// `g_digested->contains(ext)`; call only once `g_digested_ready` reads true, after which the answers are final.
bool is_digested(b_obj_arg ext) {
    digested_answers & a = get_digested_answers();
    if (a.yes.contains(ext)) return true;
    if (a.no.contains(ext)) return false;
    bool r = g_digested->contains(ext);
    (r ? a.yes : a.no).store(ext);
    return r;
}
void note_pair(uint8_t kind, read_pairs & seen, read_pairs & all, b_obj_arg ext, b_obj_arg key) {
    if (seen.count(read_pair{name(ext, true), name(key, true)})) return;
    read_pair p{name(usage_keep(ext)), name(usage_keep(key))};
    seen.insert(p);
    note_attributed(kind, p.ext.raw(), p.key.raw());
    lock_guard<mutex> lock(g_reads_mutex);
    lean_mark_mt(p.ext.raw());
    lean_mark_mt(p.key.raw());
    all.insert(std::move(p));
}
object * pairs_array(read_pairs const & ps) {
    object * a = lean_alloc_array(ps.size(), ps.size());
    size_t i = 0;
    for (auto const & p : ps) {
        object * r = lean_alloc_ctor(0, 2, 0);
        lean_inc(p.ext.raw()); lean_ctor_set(r, 0, p.ext.raw());
        lean_inc(p.key.raw()); lean_ctor_set(r, 1, p.key.raw());
        lean_array_set_core(a, i++, r);
    }
    return a;
}
}

extern "C" LEAN_EXPORT uint8 lean_usage_reads_enabled(obj_arg) {
    return atomic_load_explicit(&g_reads_on, memory_order_relaxed);
}
extern "C" void lean_set_githash_read_hook(void (*hook)(void));
static void githash_read_hook() { note_flag(read_toolchain_info); }
extern "C" LEAN_EXPORT obj_res lean_usage_enable_reads() {
    g_reads_on.store(true);
    lean_set_githash_read_hook(githash_read_hook);
    return box(0);
}
extern "C" LEAN_EXPORT obj_res lean_usage_register_digested(b_obj_arg ns) {
    for (size_t i = 0; i < lean_array_size(ns); ++i) {
        object * n = lean_array_cptr(ns)[i];
        if (object * k = g_digested->insert_kept(n)) lean_mark_mt(k);
    }
    g_digested_ready.store(true);
    return box(0);
}

extern "C" LEAN_EXPORT obj_res lean_usage_register_extension(b_obj_arg idx, b_obj_arg n, uint8 policy) {
    lock_guard<mutex> lock(g_reads_mutex);
    size_t i = lean_unbox(idx);
    if (i >= g_state_policies->size()) g_state_policies->resize(i + 1, 0);
    (*g_state_policies)[i] = policy;
    // bit 8 is `Lean.usageEntriesMember`, which selects the extension for the all-extension-entries accessor
    // (`Lean.ModuleData.entries`); the `noteUsageState` kinds are bits 1, 2 and 4
    if (policy & 8) { if (object * k = g_entry_extensions->insert_kept(n)) lean_mark_mt(k); }
    else if (object * k = g_entry_excluded->insert_kept(n)) lean_mark_mt(k);
    if (i < g_ext_names_capacity) {
        lean_inc(n);
        lean_mark_mt(n);
        g_ext_names[i].store(n, std::memory_order_release);
        // bit 16 is `Lean.usageDeclKeyedMember`
        g_decl_keyed[i].store((policy & 16) != 0, std::memory_order_release);
    }
    return box(0);
}
/* Whether the persistent extension at state index `idx` was registered with `Lean.usageDeclKeyedMember`, so that a
precise reader may read its state's local part raw (`Lean.PersistentEnvExtension.localStatePrecise`). It allocates
nothing. */
extern "C" LEAN_EXPORT uint8 lean_usage_decl_keyed(b_obj_arg idx) {
    if (!lean_is_scalar(idx)) return false;
    size_t i = lean_unbox(idx);
    return i < g_ext_names_capacity && g_decl_keyed[i].load(std::memory_order_acquire);
}
/* Registers `d`, the descriptor object of kind `kind` that registration made for state index `idx`
(`Lean.EnvExtension.registerUsageDescriptorNative`). The first registration of a slot holds. */
extern "C" LEAN_EXPORT obj_res lean_usage_register_descriptor(b_obj_arg idx, uint8 kind, b_obj_arg d) {
    if (!lean_is_scalar(idx) || kind >= g_descriptor_kinds) return box(0);
    size_t i = lean_unbox(idx);
    if (i >= g_ext_names_capacity) return box(0);
    lock_guard<mutex> lock(g_reads_mutex);
    std::atomic<object *> & slot = g_descriptors[kind * g_ext_names_capacity + i];
    if (slot.load(std::memory_order_relaxed) != nullptr) return box(0);
    lean_inc(d);
    lean_mark_mt(d);
    slot.store(d, std::memory_order_release);
    return box(0);
}
/* Whether `d` is the descriptor object of kind `kind` registered for state index `idx`: the same object, so that a
copy with a function or its name replaced is not (LINUX-2693). A reader that records its read refuses a descriptor this
rejects (`Lean.EnvExtension.refused`). It allocates nothing, so that a check made only while reads are recorded leaves
the heartbeats as they are with recording off. */
extern "C" LEAN_EXPORT uint8 lean_usage_registered_descriptor(b_obj_arg idx, uint8 kind, b_obj_arg d) {
    if (!lean_is_scalar(idx) || kind >= g_descriptor_kinds) return false;
    size_t i = lean_unbox(idx);
    if (i >= g_ext_names_capacity) return false;
    return g_descriptors[kind * g_ext_names_capacity + i].load(std::memory_order_acquire) == d;
}
/* Records that a reader refused a descriptor of extension `n` (`Lean.EnvExtension.refuseDescriptor`); the usage writer
names it in the record's `sealedReads`. */
extern "C" LEAN_EXPORT obj_res lean_usage_note_refused(b_obj_arg n, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    lock_guard<mutex> lock(g_reads_mutex);
    if (object * k = g_refused->insert_kept(n)) lean_mark_mt(k);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_refused_names() {
    lock_guard<mutex> lock(g_reads_mutex);
    return g_refused->to_array();
}
/* Records a read of every extension's entries of one module (`Lean.ModuleData.entries`): the imported state of each
extension registered with `Lean.usageEntriesMember`, whether or not the module holds entries of it, and of each other
extension the module holds entries of, unless its registration left it out (`g_entry_excluded`). That covers an
extension this process never registered, whose registering module it did not load: a `module` file's exported view
skips the private imports of its imports (LINUX-2693). */
extern "C" LEAN_EXPORT obj_res lean_usage_note_entries(obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    lock_guard<mutex> lock(g_reads_mutex);
    g_entry_extensions->for_each([](object * n) {
        if (object * k = g_states->insert_kept(n)) lean_mark_mt(k);
        note_attributed(read_state, n, nullptr);
    });
    size_t sz = lean_array_size(x);
    for (size_t j = 0; j < sz; ++j) {
        object * n = lean_ctor_get(lean_array_get_core(x, j), 0);
        if (g_entry_excluded->contains(n)) continue;
        object * k = g_states->insert_kept(n);
        if (k) lean_mark_mt(k); else k = g_states->find(n);
        note_attributed(read_state, k, nullptr);
    }
    return x;
}
/* Records a by-name read of `n`'s kernel data as attributed kind `kind` (`read_found`, or one with its selector), once
per command and thread in `seen`, and the lookup of its defining module through the same view (`resolve`). */
static obj_res note_found_as(uint8_t kind, cached_names & seen, uint8_t resolved_kind, cached_names & resolved_seen,
        b_obj_arg n, obj_arg x) {
    // acquire: a thread that sees reads on also sees resolved-name recording on, which is switched on first.
    // Neither is switched off, so a name already in this thread's found set was noted as resolved when added.
    if (!atomic_load_explicit(&g_reads_on, memory_order_acquire)) return x;
    hb_plant();
    compile_heap_keep(n);
    compile_heap_keep(x);
    object * k = seen.insert_kept(n);
    if (!k) return x;
    note_attributed(kind, k, nullptr);
    note_resolved_as(resolved_kind, resolved_seen, k, box(0));
    note_all(*g_found, k);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_found(b_obj_arg n, obj_arg x) {
    return note_found_as(read_found, get_seen_found(), read_resolved, get_seen_resolved_cmd().get(), n, x);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_found_private(b_obj_arg n, obj_arg x) {
    return note_found_as(read_found_private, get_seen_found_private_cmd().get(), read_resolved_private,
        get_seen_resolved_private_cmd().get(), n, x);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_found_provider(b_obj_arg n, obj_arg x) {
    return note_found_as(read_found_provider, get_seen_found_provider_cmd().get(), read_resolved,
        get_seen_resolved_cmd().get(), n, x);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_found_in(b_obj_arg root, b_obj_arg n, obj_arg x) {
    if (root == g_public_consts.load(std::memory_order_acquire))
        return note_found_as(read_found_public, get_seen_found_public_cmd().get(), read_resolved_public,
            get_seen_resolved_public_cmd().get(), n, x);
    if (root == g_private_consts.load(std::memory_order_acquire))
        return lean_usage_note_found_private(n, x);
    return lean_usage_note_found(n, x);
}
/* `lean_usage_note_found_in` for native readers of an imported-constants view (`src/library/const_cache.cpp`). */
extern "C" LEAN_EXPORT void lean_usage_record_found_in(b_obj_arg root, b_obj_arg n) {
    lean_usage_note_found_in(root, n, box(0));
}
/* Records that `n`'s defining module was looked up in the imported-constants view `root` (`Lean.noteResolvedIn`):
with the selector of the view it is, or `provider`'s kind when it is neither. */
extern "C" LEAN_EXPORT obj_res lean_usage_note_resolved_in(b_obj_arg root, b_obj_arg n, obj_arg x) {
    if (root == g_public_consts.load(std::memory_order_acquire))
        return note_resolved_as(read_resolved_public, get_seen_resolved_public_cmd().get(), n, x);
    if (root == g_private_consts.load(std::memory_order_acquire))
        return note_resolved_as(read_resolved_private, get_seen_resolved_private_cmd().get(), n, x);
    return lean_usage_note_resolved(n, x);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_const_views(b_obj_arg priv, b_obj_arg pub) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_acquire)) return box(0);
    object * none = nullptr;
    if (!g_private_consts.compare_exchange_strong(none, priv, std::memory_order_acq_rel)) return box(0);
    lean_mark_mt(priv); lean_inc(priv);
    lean_mark_mt(pub); lean_inc(pub);
    g_public_consts.store(pub, std::memory_order_release);
    return box(0);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_found_all(obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        g_found_all.store(true);
        note_flag(read_found_all);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_decl(b_obj_arg ext, b_obj_arg n, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    hb_plant();
    compile_heap_keep(n);
    compile_heap_keep(x);
    // Publish the immutable inventory to threads that predate the recording window. A digested extension's imported
    // state is the loaded data, whatever the exporting scope: selector `privateConst`.
    if (atomic_load_explicit(&g_digested_ready, memory_order_acquire) && is_digested(ext))
        return lean_usage_note_found_private(n, x);
    note_pair(read_decl, get_seen_decls(), *g_decls, ext, n);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_module(b_obj_arg ext, b_obj_arg mod, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_pair(read_module, get_seen_modules(), *g_modules, ext, mod);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_headers(b_obj_arg modules, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    auto & seen = get_seen_headers();
    size_t n = lean_array_size(modules);
    object ** ms = lean_array_cptr(modules);
    if (n > 0 && seen.modules.size() == n && std::equal(ms, ms + n, seen.modules.begin())) return x;
    for (size_t i = 0; i < n; ++i)
        note_single(read_header, seen.names, *g_headers, ms[i]);
    // Cache only a traversal whose names have all reached the process-wide recorder.
    seen.modules.clear();
    if (std::all_of(ms, ms + n, [](object * m) { return lean_is_scalar(m) || lean_is_persistent(m); }))
        seen.modules.assign(ms, ms + n);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_scope(b_obj_arg ext, b_obj_arg ns, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_pair(read_scope, get_seen_scopes(), *g_scopes, ext, ns);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_state(b_obj_arg idx, b_obj_arg ext, uint8 kind, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    hb_plant();
    compile_heap_keep(ext);
    compile_heap_keep(x);
    size_t i = lean_unbox(idx);
    object * registered = i < g_ext_names_capacity ? g_ext_names[i].load(std::memory_order_acquire) : nullptr;
    // No persistent extension at `i`: no policy, so nothing records (a plain extension's state holds no import data).
    if (registered == nullptr) return x;
    if (registered != ext && !lean_name_eq(registered, ext)) {
        // Not the name registered for index `i` (any caller may call the recorder): record the name given, if the
        // index records `kind`, and set no bit, so that it stands for no later read of the extension at `i`
        // (LINUX-2693).
        lock_guard<mutex> lock(g_reads_mutex);
        if (i < g_state_policies->size() && ((*g_state_policies)[i] & kind)) {
            object * k = g_states->insert_kept(ext);
            if (k) lean_mark_mt(k); else k = g_states->find(ext);
            note_attributed(read_state, k, nullptr);
        }
        return x;
    }
    // One thread-local bit per extension and kind (1, 2 or 4), under its registered name: the first sighting decides it.
    if (!get_seen_states().insert(i * 8 + kind)) return x;
    lock_guard<mutex> lock(g_reads_mutex);
    if (i < g_state_policies->size() && ((*g_state_policies)[i] & kind)) {
        if (object * k = g_states->insert_kept(ext)) lean_mark_mt(k);
        note_attributed(read_state, registered, nullptr);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_instance(b_obj_arg cls, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_instance, get_seen_instances(), *g_instances, cls);
        compile_heap_keep(cls);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_found_names() {
    lock_guard<mutex> lock(g_reads_mutex);
    return g_found->to_array();
}
/* Called by the kernel each time it unfolds the value of constant `n` (`type_checker::unfold_definition_core`), on
whichever thread runs the check, including kernel calls made during elaboration. Like `lean_usage_note_found`: one
pointer compare or one thread-local probe for a repeated name, and a name's first sighting in a thread goes to the
process-wide set. */
extern "C" LEAN_EXPORT void lean_usage_note_body_read(b_obj_arg n) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return;
    hb_plant();
    compile_heap_keep(n);
    note_single(read_body, get_seen_body_reads(), *g_body_reads, n);
}
extern "C" LEAN_EXPORT uint8 lean_usage_found_all() { return atomic_load_explicit(&g_found_all, memory_order_relaxed); }
extern "C" LEAN_EXPORT obj_res lean_usage_read_states() {
    lock_guard<mutex> lock(g_reads_mutex);
    return g_states->to_array();
}
extern "C" LEAN_EXPORT obj_res lean_usage_read_instances() {
    lock_guard<mutex> lock(g_reads_mutex);
    return g_instances->to_array();
}
extern "C" LEAN_EXPORT obj_res lean_usage_read_decls() {
    lock_guard<mutex> lock(g_reads_mutex);
    return pairs_array(*g_decls);
}
extern "C" LEAN_EXPORT obj_res lean_usage_read_modules() {
    lock_guard<mutex> lock(g_reads_mutex);
    return pairs_array(*g_modules);
}
extern "C" LEAN_EXPORT obj_res lean_usage_read_scopes() {
    lock_guard<mutex> lock(g_reads_mutex);
    return pairs_array(*g_scopes);
}
extern "C" LEAN_EXPORT obj_res lean_usage_read_headers() {
    lock_guard<mutex> lock(g_reads_mutex);
    return g_headers->to_array();
}

namespace {
// The modules whose closure membership and level (`module`), position (`moduleIdx`) or relative order
// (`moduleOrder`) a compile read: C1 rows 19, 21 and 22. Rows 20 (`modules`) and 23 (`toolchainInfo`) have no key and
// are recorded only as attributed reads (`note_flag`).
static resolved_set * g_module_members = new resolved_set();
static resolved_set * g_module_idxs = new resolved_set();
static read_pairs * g_module_orders = new read_pairs();
// The prefixes whose `modulesUnder` question (C1 row 24) with field `anyRuntimeIR`, or with field `list`, a compile
// asked.
static resolved_set * g_modules_under_ir = new resolved_set();
static resolved_set * g_modules_under_list = new resolved_set();
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_module_members_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_module_idxs_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<read_pairs>, get_seen_module_orders_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_modules_under_ir_cmd);
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_modules_under_list_cmd);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_module_member(b_obj_arg mod, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_module_member, get_seen_module_members_cmd().get(), *g_module_members, mod);
        compile_heap_keep(mod);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_module_list(obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) { note_flag(read_module_list); compile_heap_keep(x); }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_import_all_modules(obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) { note_flag(read_import_all_modules); compile_heap_keep(x); }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_module_idx(b_obj_arg mod, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_module_idx, get_seen_module_idxs_cmd().get(), *g_module_idxs, mod);
        compile_heap_keep(mod);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_module_order(b_obj_arg a, b_obj_arg b, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_pair(read_module_order, get_seen_module_orders_cmd().get(), *g_module_orders, a, b);
        compile_heap_keep(x);
    }
    return x;
}
/* `Lean.noteToolchainInfo`, and the entry for native code that reads the githash: records the `toolchainInfo`
question. */
extern "C" LEAN_EXPORT obj_res lean_usage_note_toolchain_info(obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) { note_flag(read_toolchain_info); compile_heap_keep(x); }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_modules_under_any_runtime_ir(b_obj_arg pfx, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_modules_under_ir, get_seen_modules_under_ir_cmd().get(), *g_modules_under_ir, pfx);
        compile_heap_keep(pfx);
        compile_heap_keep(x);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_modules_under_list(b_obj_arg pfx, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_modules_under_list, get_seen_modules_under_list_cmd().get(), *g_modules_under_list, pfx);
        compile_heap_keep(pfx);
        compile_heap_keep(x);
    }
    return x;
}

namespace {
/* Per command (`Lean.usageCommand`'s value), the thread CPU nanoseconds and heartbeats that threads spent while it was
their command: `lean_usage_set_command` charges each switch to the command it ends. Read only by measurement
(`.qtimes`). */
struct command_time { uint64_t cpu_ns = 0; uint64_t heartbeats = 0; };
static std::unordered_map<uint64_t, command_time> * g_command_times = new std::unordered_map<uint64_t, command_time>();
static mutex g_command_times_mutex;
LEAN_THREAD_VALUE(uint64_t, g_usage_command_cpu_since, 0);
LEAN_THREAD_VALUE(uint64_t, g_usage_command_heartbeats_since, 0);

uint64_t thread_cpu_ns() {
#if defined(LEAN_WINDOWS) || defined(LEAN_EMSCRIPTEN)
    return 0;
#else
    timespec ts;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) != 0) return 0;
    return uint64_t(ts.tv_sec) * 1000000000u + uint64_t(ts.tv_nsec);
#endif
}

/* Charges the calling thread's time and heartbeats since its last switch to its current command. */
void charge_command() {
    uint64_t cpu = thread_cpu_ns();
    uint64_t heartbeats = get_num_heartbeats();
    if (g_usage_command != 0) {
        lock_guard<mutex> lock(g_command_times_mutex);
        command_time & t = (*g_command_times)[g_usage_command];
        t.cpu_ns += cpu - g_usage_command_cpu_since;
        // the elaborator resets a thread's heartbeat count (`IO.setNumHeartbeats`), so a count can go down
        t.heartbeats += heartbeats >= g_usage_command_heartbeats_since ? heartbeats - g_usage_command_heartbeats_since : heartbeats;
    }
    g_usage_command_cpu_since = cpu;
    g_usage_command_heartbeats_since = heartbeats;
}
}

/* `Lean.usageCommand`. */
extern "C" LEAN_EXPORT uint64_t lean_usage_command() { return g_usage_command; }
/* `Lean.usageSetCommand`. */
extern "C" LEAN_EXPORT obj_res lean_usage_set_command(uint64_t cmd) {
    charge_command();
    g_usage_command = cmd;
    return box(0);
}
/* `Lean.usageCommandTimes`: per command with any charge, `(command, thread CPU nanoseconds, heartbeats)`, in order of
command, after charging the calling thread's current command. */
extern "C" LEAN_EXPORT obj_res lean_usage_command_times() {
    charge_command();
    std::vector<std::pair<uint64_t, command_time>> rows;
    {
        lock_guard<mutex> lock(g_command_times_mutex);
        rows.assign(g_command_times->begin(), g_command_times->end());
    }
    std::sort(rows.begin(), rows.end(), [](auto const & a, auto const & b) { return a.first < b.first; });
    object * r = lean_alloc_array(rows.size(), rows.size());
    for (size_t i = 0; i < rows.size(); i++) {
        object * times = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(times, 0, lean_box_uint64(rows[i].second.cpu_ns));
        lean_ctor_set(times, 1, lean_box_uint64(rows[i].second.heartbeats));
        object * row = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(row, 0, lean_box_uint64(rows[i].first));
        lean_ctor_set(row, 1, times);
        lean_array_set_core(r, i, row);
    }
    return r;
}
/* `Lean.attributedReads`: each attributed read as `(command, kind, a, b)`, `b` anonymous for a read with one key and
both for one with none, in the order recorded. */
extern "C" LEAN_EXPORT obj_res lean_usage_attributed_reads() {
    lock_guard<mutex> lock(g_attributed_mutex);
    size_t n = g_attributed->size();
    object * r = lean_alloc_array(n, n);
    for (size_t i = 0; i < n; i++) {
        attributed_read const & a = (*g_attributed)[i];
        object * keys = lean_alloc_ctor(0, 2, 0);
        object * x = a.a ? a.a : box(0);
        object * y = a.b ? a.b : box(0);
        lean_inc(x); lean_ctor_set(keys, 0, x);
        lean_inc(y); lean_ctor_set(keys, 1, y);
        object * kinded = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(kinded, 0, box(a.kind));
        lean_ctor_set(kinded, 1, keys);
        object * row = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(row, 0, lean_box_uint64(a.cmd));
        lean_ctor_set(row, 1, kinded);
        lean_array_set_core(r, i, row);
    }
    return r;
}

/* Index reads (LINUX-4034's tree recorder, made exact by S5a for the `index` questions, C1 row 8): the queries a reader
makes of discrimination trees (`Lean.noteTreeRoot`, `Lean.noteTreeKey`). A retrieval reports each key it computes with
the node and its children. The recorder keeps no reference to a node (recorders keep none of the compile's objects,
LINUX-2693's heartbeat rule): it knows a node by its identity (`tree_id`: its address and its expression data); a child
position takes the key of the first node of its identity computed after it, unless the retrieval dropped the child
first (`tree_slot`). A key is kept exactly (`tree_key`): its key word (`Lean.ModuleUsage.IndexKeyWord`) and the object
its word names, a constant's or projection's name or a literal's value, which the recorder keeps a reference to, as
the name recorders keep the names they note. It writes the query's key tree in preorder, the children in the order the
retrieval pops them (the last element of `args` first): a node whose key the retrieval never computed, because the walk
stopped before it, is `IndexKeyWord.unknown`. Each query is recorded with the command it ran in and the tree it ran on
(`Lean.usageTreeId`: an indexed extension's trie). A query on a tree of no indexed extension (tree 0: a `simp only`
set, a local index, any caller that names no tree) still opens a frame, so that the keys a nested retrieval computes
never land in another query, but it records nothing. Distinct queries are kept once per command.

A query an exception ends (an `isDefEqStuck` during instance synthesis, an interrupt) leaves its frame on its thread's
stack. It is still a query the reader made, of the keys computed until then: the next end on the thread below it,
the thread's exit, or the usage writer (`lean_usage_tree_queries`, through the registry of every thread's stack)
writes it like any other, its unreached positions unknown. An event of one mode never lands in a frame of the other.

Nothing here allocates a Lean object while a compile elaborates: heartbeats count small-object allocations.

Bounds: a frame holds at most `tree_frame_nodes_max` nodes (later ones stay unknown, which the writer finds when it
reruns the query and then reads the extension whole), a stack at most `tree_frames_max` frames, and the process at most
`tree_queries_max` distinct queries; past the last two the recorder overflows and the usage writer turns every read by
key into a whole-state read. */
namespace {
constexpr size_t tree_queries_max = 1000000;
constexpr size_t tree_frame_nodes_max = 512;
constexpr size_t tree_frames_max = 256;
// `Lean.noteTreeRoot` and `Lean.noteTreeKey` flags: bit 1 a unification retrieval (`getUnify`), else strict
constexpr uint8 tree_flag_unify = 2;
// the kinds of a recorded row, its third word (`Lean.usageTreeQueries`), as the `index` modes number them where they
// are one: a strict query, a unification query, a root probe, a returned value, a root bucket read, a name asked about,
// a grind symbol found
constexpr uint64_t tree_kind_strict = 0;
constexpr uint64_t tree_kind_unify = 1;
constexpr uint64_t tree_kind_probe = 2;
constexpr uint64_t tree_kind_returned = 3;
constexpr uint64_t tree_kind_bucket = 5;
constexpr uint64_t tree_kind_name = 6;
constexpr uint64_t tree_kind_symbol = 7;
// the key word of a position never keyed, and of a key whose fields no key word holds (an arity past 2^24)
constexpr uint64_t tree_word_unknown = 0;
constexpr uint64_t tree_word_unencodable = 0xffffffffffffffffull;
/* A key as the `index` questions name it: its key word (`IndexKeyWord`: tag, the constructor's argument count, a
projection's field index) and, for a constant or projection, its name, for a literal, its value (a nat, scalar or
not, or a string); null for no object. */
struct tree_key {
    uint64_t word = tree_word_unknown;
    object * obj = nullptr;
};
bool tree_word_holds_object(uint64_t w) {
    uint64_t t = w & 0xff;
    return w != tree_word_unencodable && (t == 4 || t == 6 || t == 7 || t == 8);
}
/* A thread's representatives of the names and strings its rows hold: one per value, each with one reference the
recorder keeps until the process ends, so that its address names that value in every row of the thread and no other
object ever takes it. Looked up by the value's cached hash, then by pointer or structural equality: no Lean object is
allocated. Each is marked multi-threaded (`lean_mark_mt`), since the usage writer reads it from its own thread. A nat
literal past the scalar range keeps a reference per key (rare). */
struct tree_interned {
    std::unordered_map<uint64_t, std::vector<object *>> names, strings;
};
MK_THREAD_LOCAL_GET_DEF(tree_interned, get_tree_interned);
object * tree_keep(object * o) {
    lean_mark_mt(o);
    lean_inc(o);
    return o;
}
object * tree_intern_name(b_obj_arg n) {
    if (lean_is_scalar(n)) return n;
    auto & bucket = get_tree_interned().names[lean_name_hash(n)];
    for (object * c : bucket)
        if (c == n || lean_name_eq(c, n)) return c;
    bucket.push_back(tree_keep(n));
    return n;
}
object * tree_intern_string(b_obj_arg s) {
    auto & bucket = get_tree_interned().strings[lean_string_hash(s)];
    for (object * c : bucket)
        if (c == s || lean_string_eq(c, s)) return c;
    bucket.push_back(tree_keep(s));
    return s;
}
/* The key `k` (`Lean.Meta.DiscrTree.Key`: `star`, `other`, `lit`, `fvar`, `const`, `arrow`, `proj` in that order) as a
`tree_key`, reading its fields only; its object is the thread's representative (`tree_intern_name`). */
tree_key tree_key_of(b_obj_arg k) {
    auto small = [](object * n, uint64_t bound, uint64_t & out) {
        if (!lean_is_scalar(n)) return false;
        size_t v = lean_unbox(n);
        if (v >= bound) return false;
        out = v;
        return true;
    };
    auto literal = [](object * l) -> tree_key {
        object * v = lean_ctor_get(l, 0);
        if (lean_ptr_tag(l) != 0) return {7, tree_intern_string(v)};
        if (!lean_is_scalar(v)) tree_keep(v);
        return {6, v};
    };
    auto keep = [](object * o) { return tree_intern_name(o); };
    if (lean_is_scalar(k)) {
        switch (lean_unbox(k)) {
        case 0: return {1};
        case 1: return {2};
        case 5: return {3};
        default: return {tree_word_unencodable};
        }
    }
    uint64_t a = 0, i = 0;
    switch (lean_ptr_tag(k)) {
    case 2:
        return literal(lean_ctor_get(k, 0));
    case 3:
        if (!small(lean_ctor_get(k, 1), uint64_t(1) << 24, a)) return {tree_word_unencodable};
        return {5 | a << 8};
    case 4:
        if (!small(lean_ctor_get(k, 1), uint64_t(1) << 24, a)) return {tree_word_unencodable};
        return {4 | a << 8, keep(lean_ctor_get(k, 0))};
    case 6:
        if (!small(lean_ctor_get(k, 1), uint64_t(1) << 32, i) || !small(lean_ctor_get(k, 2), uint64_t(1) << 24, a))
            return {tree_word_unencodable};
        return {8 | a << 8 | i << 32, keep(lean_ctor_get(k, 0))};
    default:
        return {tree_word_unencodable};
    }
}
// Appends `k` to a recorded row: its word, then its object's address when its word names one.
void tree_push_key(std::vector<uint64_t> & out, tree_key const & k) {
    out.push_back(k.word);
    if (tree_word_holds_object(k.word)) out.push_back(reinterpret_cast<uintptr_t>(k.obj));
}
/* A node's identity: its address and its expression data (`Expr.data`: hash, depth, flags). The recorder holds no
reference to a node, so the compile may free a node during the query and allocate another at its address; the
retrieval's skip events (`lean_usage_tree_skip`) keep a position from taking such a node's key.

A child position is a slot (`tree_slot`), made when its parent's key is computed from the parent's children `args`.
While the retrieval holds the child, the slot is open, and the first key event of the child's identity claims it: a
live object owns its address, so that event is the child's own. Where the retrieval drops a child unkeyed (a star
edge, a key mismatch, a missing edge, a stop point), it sends a skip event first, while the child is alive: the slot
becomes skipped and keeps a content hash of the child (`tree_shape_hash`). A skipped slot is claimed only by a key
event of its identity whose content hash is equal (the same child, keyed on another branch); an impostor at a freed
address with equal data needs both hashes to collide (32 and 64 bits). A child past the hash's node budget is skipped
without a hash and never claimed. A held child (`tree_slot::held`: a field of the root, which the retrieval's caller
holds until the query ends, or of a held child) is never freed during the query, so it needs no hash: any key event
of its identity is its own. A key event that claims no slot makes no node: its position is another's, and its
keys could only describe a node already written. A slot no node claimed is unknown, so a node's key never
stands for a position the retrieval made before the node and never reached. */
struct tree_id {
    object * p;
    uint64_t data;
    bool operator==(tree_id const & o) const { return p == o.p && data == o.data; }
};
struct tree_id_hash {
    size_t operator()(tree_id const & i) const {
        uint64_t h = reinterpret_cast<uintptr_t>(i.p) * 0x9e3779b97f4a7c15ull;
        h ^= i.data + 0x7f4a7c15ull + (h << 6) + (h >> 2);
        return static_cast<size_t>(h);
    }
};
struct tree_slot {
    tree_id id;
    int32_t node = -1;  // the node that claimed it, or -1
    // the child is a field of an object the query's root holds (`tree_held_field`): alive until the query ends, so it
    // owns its address, and a key event of its identity is its own even after a skip
    bool held = false;
    // for a held slot, the path the check mode walks (`g_tree_held_check_test`): the held slot whose child this one's
    // is a field of (-1 for the root's) and the field (`tree_held_field`)
    int32_t held_parent = -1;
    uint32_t held_step = 0;
    bool skipped = false;  // dropped unkeyed: claimed only with the content hash `hash`, unless `held`
    bool hashed = false;  // `hash` holds the child's content hash (false past the hash's budget: never claimed)
    uint64_t hash = 0;
};
struct tree_node {
    tree_key key;
    std::vector<uint32_t> children;  // slots
};
struct tree_frame {
    // compared by address only, with the root of the query that ends (`lean_usage_tree_end`), which its caller holds
    // until then
    object * root = nullptr;
    uint8 mode = 0;  // 0 strict (`getMatch`), 1 unification (`getUnify`)
    uint64_t tree = 0;  // `Lean.usageTreeId`; 0: a tree of no indexed extension, recorded nowhere
    tree_key key;
    uint64_t cmd = 0;  // the command the query ran in (`g_usage_command` at its root)
    std::vector<uint32_t> children;  // the root's slots
    std::vector<tree_slot> slots;
    std::vector<tree_node> nodes;
    std::unordered_multimap<tree_id, uint32_t, tree_id_hash> unclaimed;     // identity -> slots no node claimed
    // under `g_tree_skip_off_test` only: the slots skip events dropped since the last key event
    std::vector<uint32_t> dropped;
    // under `g_compile_heap_test` only: every node, child and children array the frame was told of, each with one
    // reference it owns until the query ends (`tree_hold`)
    std::vector<object *> held;
};
// Under `g_compile_heap_test`: holds `o`, the array `args` and its elements until the frame ends. The retrieval then
// finds the arrays it would update in place shared (`getMatchRoot` pops the root's children as its work list), copies
// them and counts the copies, as it does for any object a recorder keeps.
void tree_hold(tree_frame & f, b_obj_arg o, b_obj_arg args) {
    if (!g_compile_heap_test) return;
    compile_heap_keep(o);
    lean_inc(o);
    f.held.push_back(o);
    lean_inc(args);
    f.held.push_back(args);
    for (size_t i = 0; i < lean_array_size(args); ++i) {
        object * c = lean_array_get_core(args, i);
        lean_inc(c);
        f.held.push_back(c);
    }
}
void tree_release(tree_frame & f) {
    for (object * o : f.held) lean_dec(o);
    f.held.clear();
}
// `LEAN_USAGE_TREE_SKIP_OFF_TEST=1` (a test switch, read once at startup): skip events do not skip, and the next key
// event claims each slot they dropped, as a temporary the compile allocates at a freed child's address would if the
// retrieval sent no skip (the `tk_skip_*` cases' removal control).
static bool const g_tree_skip_off_test = [] {
    char const * v = std::getenv("LEAN_USAGE_TREE_SKIP_OFF_TEST");
    return v != nullptr && v[0] == '1' && v[1] == 0;
}();
// `LEAN_USAGE_TREE_HELD_OFF_TEST=1` (a test switch, read once at startup): no child is held (`tree_slot::held`), so
// each dropped child takes the content hash (the `tk_skip_held*` cases' removal control).
static bool const g_tree_held_off_test = [] {
    char const * v = std::getenv("LEAN_USAGE_TREE_HELD_OFF_TEST");
    return v != nullptr && v[0] == '1' && v[1] == 0;
}();
// `LEAN_USAGE_TREE_HELD_CHECK_TEST=1` (a test switch, read once at startup): each claim through a held slot follows the
// slot's fields from the query's root and stops the process unless they reach the claimant (`tree_held_check`).
static bool const g_tree_held_check_test = [] {
    char const * v = std::getenv("LEAN_USAGE_TREE_HELD_CHECK_TEST");
    return v != nullptr && v[0] == '1' && v[1] == 0;
}();
uint64_t tree_mix(uint64_t h, uint64_t w) {
    h ^= w + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
    h *= 0xbf58476d1ce4e5b9ull;
    return h ^ (h >> 31);
}
// The node budget of a skipped child's content hash (`tree_shape_hash`). `LEAN_USAGE_TREE_ID_BUDGET_TEST=<n>` (a test
// switch, read once at startup) sets it (tk_skip_budget).
static size_t const g_tree_shape_budget = [] {
    char const * v = std::getenv("LEAN_USAGE_TREE_ID_BUDGET_TEST");
    size_t n = v ? static_cast<size_t>(std::strtoull(v, nullptr, 10)) : 0;
    return n > 0 ? n : static_cast<size_t>(4096);
}();
/* A 64-bit hash of the whole contents of `e`, in preorder, beside `Expr.data`'s 32-bit hash: the constructor of each
node, the full 64-bit name hash of each constant, free and meta variable and projection, each bound variable's index,
the literals, and the data of each node (which covers the levels of a sort or constant and the binder info); `none`
when `e` has more than `g_tree_shape_budget` nodes (counting shared ones each time). It reads fields only (no reference
count changes, no Lean allocation). */
std::optional<uint64_t> tree_shape_hash(object * e) {
    static thread_local std::vector<object *> stack;
    stack.clear();
    size_t seen = 0;
    uint64_t h = 0;
    stack.push_back(e);
    while (!stack.empty()) {
        object * o = stack.back();
        stack.pop_back();
        if (++seen > g_tree_shape_budget) return std::nullopt;
        unsigned tag = lean_ptr_tag(o);
        h = tree_mix(tree_mix(h, tag), lean_expr_data(o));
        switch (static_cast<expr_kind>(tag)) {
        case expr_kind::FVar: case expr_kind::MVar: case expr_kind::Const:
            h = tree_mix(h, lean_name_hash(lean_ctor_get(o, 0)));
            break;
        case expr_kind::BVar: {
            object * i = lean_ctor_get(o, 0);
            if (lean_is_scalar(i)) h = tree_mix(h, lean_unbox(i));
            break;
        }
        case expr_kind::Lit: {
            object * l = lean_ctor_get(o, 0);
            object * v = lean_ctor_get(l, 0);
            if (lean_is_scalar(v)) h = tree_mix(h, lean_unbox(v));
            else if (lean_ptr_tag(l) == 1) h = tree_mix(h, lean_string_hash(v));
            break;
        }
        case expr_kind::App:
            stack.push_back(lean_ctor_get(o, 1));
            stack.push_back(lean_ctor_get(o, 0));
            break;
        case expr_kind::Lambda: case expr_kind::Pi:
            stack.push_back(lean_ctor_get(o, 2));
            stack.push_back(lean_ctor_get(o, 1));
            break;
        case expr_kind::Let:
            stack.push_back(lean_ctor_get(o, 3));
            stack.push_back(lean_ctor_get(o, 2));
            stack.push_back(lean_ctor_get(o, 1));
            break;
        case expr_kind::MData:
            stack.push_back(lean_ctor_get(o, 1));
            break;
        case expr_kind::Proj: {
            object * i = lean_ctor_get(o, 1);
            h = tree_mix(h, lean_name_hash(lean_ctor_get(o, 0)));
            if (lean_is_scalar(i)) h = tree_mix(h, lean_unbox(i));
            stack.push_back(lean_ctor_get(o, 2));
            break;
        }
        default:  // Sort: the data's hash covers the level
            break;
        }
    }
    return h;
}
tree_id tree_id_of(object * e) {
    return {e, lean_expr_data(e)};
}
struct tree_words_hash {
    size_t operator()(std::vector<uint64_t> const & v) const {
        uint64_t h = 1469598103934665603ull;
        for (uint64_t w : v) { h ^= w; h *= 1099511628211ull; h ^= h >> 29; }
        return static_cast<size_t>(h);
    }
};
// Each recorded row, `[cmd, tree, kind, ...]` (`tree_record`, `lean_usage_tree_bucket`, `lean_usage_tree_returned`), a
// key object as its address: distinct rows, once per command since the command is a word. Guarded by `g_tree_mutex`;
// like the mutexes below, never freed, so a thread that exits while the process ends never locks a destroyed mutex.
using tree_query_set = std::unordered_set<std::vector<uint64_t>, tree_words_hash>;
static mutex * g_tree_mutex = new mutex();
static tree_query_set * g_tree_queries = new tree_query_set();
static atomic<bool> g_tree_overflow(false);
MK_THREAD_LOCAL_GET_DEF(tree_query_set, get_tree_seen);

// Adds query `q`. `local`: deduplicate on this thread first (`get_tree_seen`); a thread's exit, whose thread-local
// state may already be finalized, adds without it.
void tree_add_query(std::vector<uint64_t> && q, bool local) {
    if (g_tree_overflow.load(memory_order_relaxed)) return;
    if (local) {
        tree_query_set & s = get_tree_seen();
        if (s.size() >= tree_queries_max) {
            g_tree_overflow.store(true);
            return;
        }
        if (!s.insert(q).second) return;
    }
    lock_guard<mutex> lock(*g_tree_mutex);
    if (g_tree_queries->size() >= tree_queries_max) {
        g_tree_overflow.store(true);
        return;
    }
    g_tree_queries->insert(std::move(q));
}
struct tree_writer {
    tree_frame const & f;
    std::vector<uint64_t> out;
    explicit tree_writer(tree_frame const & frame) : f(frame) {}
    void children(std::vector<uint32_t> const & cs) {
        for (size_t k = cs.size(); k-- > 0;) node(cs[k]);
    }
    void node(uint32_t s) {
        int32_t n = f.slots[s].node;
        if (n < 0) { out.push_back(tree_word_unknown); return; }
        tree_push_key(out, f.nodes[n].key);
        children(f.nodes[n].children);
    }
};
// Records the query of `f`, unless its tree is no indexed extension's: `[cmd, tree, kind, keys...]`. Reads only the
// frame, so another thread may do it while `f`'s is idle.
void tree_record(tree_frame const & f, bool local) {
    if (f.tree == 0) return;
    tree_writer w(f);
    w.out.push_back(f.cmd);
    w.out.push_back(f.tree);
    w.out.push_back(f.mode == 1 ? tree_kind_unify : tree_kind_strict);
    tree_push_key(w.out, f.key);
    w.children(f.children);
    tree_add_query(std::move(w.out), local);
}
// The field of `o` that stores `c`, by address, read from `o`: an argument of an application on `o`'s spine (`k`
// applications below `o`), the structure of a projection on it, a binder's domain or body, or, for `o` itself
// metadata, its expression. These are the children `getKeyArgs` returns of an `o` it did not reduce; a child of a
// reduced `o` (beta, an unfolded abbreviation, an instantiated metavariable) is another object's field, and not found,
// even where it equals one. As a step `kind << 24 | k` (`tree_held_step` follows it); none if no such field holds `c`.
constexpr uint32_t tree_step_arg = 1, tree_step_proj = 2, tree_step_domain = 3, tree_step_body = 4, tree_step_mdata = 5;
std::optional<uint32_t> tree_held_field(object * o, object * c) {
    if (static_cast<expr_kind>(lean_ptr_tag(o)) == expr_kind::MData)
        return lean_ctor_get(o, 1) == c ? std::optional<uint32_t>(tree_step_mdata << 24) : std::nullopt;
    for (uint32_t k = 0; k < (1u << 24); ++k) {
        switch (static_cast<expr_kind>(lean_ptr_tag(o))) {
        case expr_kind::App:
            if (lean_ctor_get(o, 1) == c) return tree_step_arg << 24 | k;
            o = lean_ctor_get(o, 0);
            break;
        case expr_kind::Proj:
            if (lean_ctor_get(o, 2) == c) return tree_step_proj << 24 | k;
            return std::nullopt;
        case expr_kind::Lambda: case expr_kind::Pi:
            if (lean_ctor_get(o, 1) == c) return tree_step_domain << 24 | k;
            if (lean_ctor_get(o, 2) == c) return tree_step_body << 24 | k;
            return std::nullopt;
        default:
            return std::nullopt;
        }
    }
    return std::nullopt;
}
// The object at the field `step` (`tree_held_field`) of `o`, or null where `o` has no such field.
object * tree_held_step(object * o, uint32_t step) {
    uint32_t kind = step >> 24, k = step & 0xffffff;
    auto is = [&](expr_kind x) { return static_cast<expr_kind>(lean_ptr_tag(o)) == x; };
    if (kind == tree_step_mdata) return is(expr_kind::MData) ? lean_ctor_get(o, 1) : nullptr;
    for (uint32_t i = 0; i < k; ++i) {
        if (!is(expr_kind::App)) return nullptr;
        o = lean_ctor_get(o, 0);
    }
    switch (kind) {
    case tree_step_arg: return is(expr_kind::App) ? lean_ctor_get(o, 1) : nullptr;
    case tree_step_proj: return is(expr_kind::Proj) ? lean_ctor_get(o, 2) : nullptr;
    case tree_step_domain: return is(expr_kind::Lambda) || is(expr_kind::Pi) ? lean_ctor_get(o, 1) : nullptr;
    case tree_step_body: return is(expr_kind::Lambda) || is(expr_kind::Pi) ? lean_ctor_get(o, 2) : nullptr;
    default: return nullptr;
    }
}
// Under `g_tree_held_check_test`: the fields of held slot `s`'s path, read from the query's root on, must lead to the
// claimant `e`, its address and its data; else the process stops with a message.
void tree_held_check(tree_frame const & f, uint32_t s, object * e) {
    std::vector<uint32_t> chain;
    for (int32_t t = static_cast<int32_t>(s); t >= 0; t = f.slots[t].held_parent)
        chain.push_back(static_cast<uint32_t>(t));
    object * o = f.root;
    for (size_t i = chain.size(); i-- > 0 && o != nullptr;) o = tree_held_step(o, f.slots[chain[i]].held_step);
    if (o != e || lean_expr_data(o) != f.slots[s].id.data) {
        std::fprintf(stderr, "LEAN_USAGE_TREE_HELD_CHECK: a claim through a held slot does not reach its child "
            "(path of %zu fields)\n", chain.size());
        std::abort();
    }
}
// Makes a slot for each element of `args`, unclaimed; `args` are the children of `parent`, and `held` whether `parent`
// is held until the query ends: the root (its retrieval passes it to the query's end, `Lean.noteTreeEnd`), or the
// child of the held slot `held_slot`.
std::vector<uint32_t> tree_slots(tree_frame & f, b_obj_arg args, b_obj_arg parent, bool held, int32_t held_slot) {
    size_t n = lean_array_size(args);
    std::vector<uint32_t> cs(n);
    for (size_t i = 0; i < n; ++i) {
        uint32_t s = static_cast<uint32_t>(f.slots.size());
        object * c = lean_array_get_core(args, i);
        tree_id id = tree_id_of(c);
        f.slots.push_back({id});
        if (held && !g_tree_held_off_test) {
            if (auto step = tree_held_field(parent, c)) {
                tree_slot & sl = f.slots.back();
                sl.held = true;
                sl.held_parent = held_slot;
                sl.held_step = *step;
            }
        }
        f.unclaimed.emplace(id, s);
        cs[i] = s;
    }
    return cs;
}
struct tree_stack {
    mutex m;
    std::vector<tree_frame> frames;
};
// Lock order: `g_tree_stacks_mutex`, then a stack's `m`, then `g_tree_mutex`.
static mutex * g_tree_stacks_mutex = new mutex();
static std::vector<tree_stack *> * g_tree_stacks = new std::vector<tree_stack *>();
// A thread's stack, in the registry while the thread lives. At its exit (a thread finalizer, which may run after the
// thread's other thread-local state is finalized: it touches none) it records the frames left on it while the stack
// is still registered, so a snapshot (`lean_usage_tree_queries`) sees them either on the stack or recorded.
struct tree_stack_holder {
    tree_stack * s;
    tree_stack_holder() : s(new tree_stack()) {
        lock_guard<mutex> lock(*g_tree_stacks_mutex);
        g_tree_stacks->push_back(s);
    }
    ~tree_stack_holder() {
        {
            lock_guard<mutex> lock(*g_tree_stacks_mutex);
            {
                lock_guard<mutex> lock2(s->m);
                for (tree_frame const & f : s->frames) tree_record(f, false);
            }
            g_tree_stacks->erase(std::remove(g_tree_stacks->begin(), g_tree_stacks->end(), s), g_tree_stacks->end());
        }
        delete s;
    }
};
MK_THREAD_LOCAL_GET_DEF(tree_stack_holder, get_tree_stack);
}

extern "C" LEAN_EXPORT obj_res lean_usage_tree_root(b_obj_arg e, b_obj_arg k, b_obj_arg args, uint64_t tree,
    uint8 flags, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    tree_stack & st = *get_tree_stack().s;
    lock_guard<mutex> lock(st.m);
    auto & fs = st.frames;
    if (fs.size() >= tree_frames_max) {
        // a query that opens no frame would hand its keys to the frame below it: the record is incomplete
        g_tree_overflow.store(true);
        return x;
    }
    fs.emplace_back();
    tree_frame & f = fs.back();
    f.root = e;
    f.mode = (flags & tree_flag_unify) ? 1 : 0;
    f.tree = tree;
    if (tree != 0) {
        f.key = tree_key_of(k);
        f.cmd = g_usage_command;
    }
    if (tree != 0) f.children = tree_slots(f, args, e, true, -1);
    tree_hold(f, e, args);
    compile_heap_keep(x);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_tree_key(b_obj_arg e, b_obj_arg k, b_obj_arg args, uint8 flags, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    tree_stack & st = *get_tree_stack().s;
    lock_guard<mutex> lock(st.m);
    auto & fs = st.frames;
    uint8 mode = (flags & tree_flag_unify) ? 1 : 0;
    if (fs.empty() || fs.back().mode != mode || fs.back().tree == 0) return x;
    tree_frame & f = fs.back();
    tree_hold(f, e, args);
    compile_heap_keep(x);
    tree_id id = tree_id_of(e);
    // the open slots of this identity made before now, and the skipped ones whose child had this content; then the
    // node's own slots, after, so a node never claims a position below itself
    static thread_local std::vector<uint32_t> claims;
    claims.clear();
    std::optional<uint64_t> h;
    bool hashed = false;
    auto range = f.unclaimed.equal_range(id);
    for (auto s = range.first; s != range.second; ++s) {
        tree_slot const & sl = f.slots[s->second];
        if (sl.skipped && !sl.held) {
            if (!hashed) { h = tree_shape_hash(e); hashed = true; }
            if (!sl.hashed || !h || *h != sl.hash) continue;
        }
        claims.push_back(s->second);
    }
    if (LEAN_UNLIKELY(g_tree_skip_off_test)) {
        for (uint32_t s : f.dropped) if (f.slots[s].node < 0) claims.push_back(s);
        f.dropped.clear();
    }
    // a node that claims nothing is another position's, already written; past the bound a node claims nothing, so its
    // slots stay unknown
    if (claims.empty() || f.nodes.size() >= tree_frame_nodes_max) return x;
    int32_t n = static_cast<int32_t>(f.nodes.size());
    f.nodes.push_back({tree_key_of(k), {}});
    // a held slot's child owns its address: the node is that child, held through that slot
    int32_t held_via = -1;
    for (uint32_t s : claims) {
        if (f.slots[s].held) {
            if (held_via < 0) held_via = static_cast<int32_t>(s);
            if (LEAN_UNLIKELY(g_tree_held_check_test)) tree_held_check(f, s, e);
        }
        f.slots[s].node = n;
        auto r = f.unclaimed.equal_range(f.slots[s].id);
        for (auto it = r.first; it != r.second; ++it)
            if (it->second == s) { f.unclaimed.erase(it); break; }
    }
    f.nodes[n].children = tree_slots(f, args, e, held_via >= 0, held_via);
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_tree_skip(b_obj_arg es, uint8 flags, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    tree_stack & st = *get_tree_stack().s;
    lock_guard<mutex> lock(st.m);
    auto & fs = st.frames;
    uint8 mode = (flags & tree_flag_unify) ? 1 : 0;
    if (fs.empty() || fs.back().mode != mode || fs.back().tree == 0) return x;
    tree_frame & f = fs.back();
    compile_heap_keep(x);
    for (size_t i = 0; i < lean_array_size(es); ++i) {
        object * c = lean_array_get_core(es, i);
        auto range = f.unclaimed.equal_range(tree_id_of(c));
        std::optional<uint64_t> h;
        bool hashed = false;
        for (auto s = range.first; s != range.second; ++s) {
            tree_slot & sl = f.slots[s->second];
            if (sl.skipped) continue;
            if (LEAN_UNLIKELY(g_tree_skip_off_test)) { f.dropped.push_back(s->second); continue; }
            sl.skipped = true;
            if (sl.held) continue;
            // while the child is alive: a later claim must show the same content
            if (!hashed) { h = tree_shape_hash(c); hashed = true; }
            sl.hashed = h.has_value();
            sl.hash = h.value_or(0);
        }
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_tree_end(b_obj_arg e, obj_arg x) {
    if (!atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    tree_stack & st = *get_tree_stack().s;
    lock_guard<mutex> lock(st.m);
    auto & fs = st.frames;
    // A frame above the query's own belongs to a query an exception ended: it is recorded too.
    while (!fs.empty()) {
        bool mine = fs.back().root == e;
        tree_record(fs.back(), true);
        tree_release(fs.back());
        fs.pop_back();
        if (mine) break;
    }
    return x;
}
/* A root look-up of tree `tree` (`Lean.noteTreeBucket`): with `mode` 0 a probe of whether the root has a child `k`
(`getMatchWithExtra`'s `mayMatchPrefix`), else a read of that child's whole bucket (`getMatchLiberal`); recorded as
`[cmd, tree, kind, key]`. Nothing for tree 0. */
extern "C" LEAN_EXPORT obj_res lean_usage_tree_bucket(uint64_t tree, b_obj_arg k, uint8 mode, obj_arg x) {
    if (tree == 0 || !atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    std::vector<uint64_t> q{g_usage_command, tree, mode == 0 ? tree_kind_probe : tree_kind_bucket};
    tree_push_key(q, tree_key_of(k));
    tree_add_query(std::move(q), true);
    return x;
}
/* A value a retrieval on tree `tree` returned (`Lean.noteTreeReturned`), by its name and orientation `inv`, for the
usage writer's own check: `[cmd, tree, 3, inv, name]`, the name the thread's representative (`tree_intern_name`).
Nothing for tree 0. */
extern "C" LEAN_EXPORT obj_res lean_usage_tree_returned(uint64_t tree, b_obj_arg n, uint8 inv, obj_arg x) {
    if (tree == 0 || !atomic_load_explicit(&g_reads_on, memory_order_relaxed)) return x;
    compile_heap_keep(x);
    tree_add_query({g_usage_command, tree, tree_kind_returned, inv, reinterpret_cast<uintptr_t>(tree_intern_name(n))},
        true);
    return x;
}
namespace {
// The name a recorded key's object stands for (`Lean.ModuleUsage.IndexKeyWord`): a constant's or projection's own name,
// a nat literal's `.num .anonymous n`, a string literal's `.str .anonymous s`. Allocates: the writer calls it.
object * tree_key_name(uint64_t word, object * o) {
    switch (word & 0xff) {
    case 6: return name(name(), nat(o, true)).steal();
    case 7: return name(name(), string_ref(o, true)).steal();
    default: lean_inc(o); return o;
    }
}
}
/* `Lean.usageTreeQueries`: the distinct rows recorded so far, each as its words (`[cmd, tree, kind, ...]`, a key
object's address left out) and the names its keys' objects stand for, in order. */
extern "C" LEAN_EXPORT obj_res lean_usage_tree_queries() {
    // The frames queries left on every thread's stack, which an exception ended, recorded once and kept: their
    // references stay with their threads.
    {
        lock_guard<mutex> lock(*g_tree_stacks_mutex);
        for (tree_stack * s : *g_tree_stacks) {
            lock_guard<mutex> lock2(s->m);
            for (tree_frame const & f : s->frames) tree_record(f, true);
        }
    }
    lock_guard<mutex> lock(*g_tree_mutex);
    std::vector<std::vector<uint64_t>> qs(g_tree_queries->begin(), g_tree_queries->end());
    object * a = lean_alloc_array(qs.size(), qs.size());
    for (size_t i = 0; i < qs.size(); ++i) {
        std::vector<uint64_t> const & r = qs[i];
        std::vector<uint64_t> words;
        std::vector<object *> names;
        for (size_t k = 0; k < r.size() && k < 3; ++k) words.push_back(r[k]);
        auto name_at = [&](size_t k) {
            object * n = reinterpret_cast<object *>(static_cast<uintptr_t>(r[k]));
            lean_inc(n);
            names.push_back(n);
        };
        if (r.size() >= 3 && r[2] == tree_kind_returned) {
            if (r.size() == 5) {
                words.push_back(r[3]);
                name_at(4);
            }
        } else if (r.size() >= 3 && (r[2] == tree_kind_name || r[2] == tree_kind_symbol)) {
            if (r.size() == 4) name_at(3);
        } else {
            for (size_t k = 3; k < r.size(); ++k) {
                words.push_back(r[k]);
                if (tree_word_holds_object(r[k]) && k + 1 < r.size()) {
                    names.push_back(tree_key_name(r[k], reinterpret_cast<object *>(static_cast<uintptr_t>(r[k + 1]))));
                    ++k;
                }
            }
        }
        object * ws = lean_alloc_array(words.size(), words.size());
        for (size_t k = 0; k < words.size(); ++k) lean_array_set_core(ws, k, lean_box_uint64(words[k]));
        object * ns = lean_alloc_array(names.size(), names.size());
        for (size_t k = 0; k < names.size(); ++k) lean_array_set_core(ns, k, names[k]);
        object * row = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(row, 0, ws);
        lean_ctor_set(row, 1, ns);
        lean_array_set_core(a, i, row);
    }
    return a;
}
extern "C" LEAN_EXPORT uint8 lean_usage_tree_complete() {
    return !g_tree_overflow.load();
}

/* The rest of what a reader observes of an indexed extension it reads by key: the extensions it read so
(`Lean.noteTreeKeyed`, an attributed read `read_tree_keyed`), and the names it asked an index about
(`Lean.noteTreeName`) or the grind symbols it found (`Lean.noteTreeSymbol`), each a recorder row `[cmd, 0, kind, name]`
(kind `tree_kind_name` or `tree_kind_symbol`, the name by address, with a reference the recorder keeps). A running simp
set's accessor's whole read of an extension (`Lean.noteTreeWhole`) is a `(command, tag)` row
(`lean_usage_tree_whole_reads`): the question trace's writer asks their questions per command. */
static resolved_set * g_tree_keyed = new resolved_set();
struct tree_whole_read { uint64_t cmd; uint64_t tag; };
static std::vector<tree_whole_read> * g_tree_whole_reads = new std::vector<tree_whole_read>();
namespace {
MK_THREAD_LOCAL_GET_DEF(per_command<resolved_set>, get_seen_tree_keyed_cmd);
struct tag_set {
    std::unordered_set<uint64_t> tags;
    void clear() { tags.clear(); }
};
MK_THREAD_LOCAL_GET_DEF(per_command<tag_set>, get_seen_tree_whole_cmd);
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_tree_keyed(b_obj_arg ext, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        note_single(read_tree_keyed, get_seen_tree_keyed_cmd().get(), *g_tree_keyed, ext);
        compile_heap_keep(x);
    }
    return x;
}
/* `Lean.noteTreeName` (`symbol` 0) and `Lean.noteTreeSymbol` (`symbol` 1). */
extern "C" LEAN_EXPORT obj_res lean_usage_note_tree_name(b_obj_arg n, uint8 symbol, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        compile_heap_keep(x);
        tree_add_query({g_usage_command, 0, symbol ? tree_kind_symbol : tree_kind_name,
            reinterpret_cast<uintptr_t>(tree_intern_name(n))}, true);
    }
    return x;
}
extern "C" LEAN_EXPORT obj_res lean_usage_note_tree_whole(uint64_t tag, obj_arg x) {
    if (atomic_load_explicit(&g_reads_on, memory_order_relaxed)) {
        if (get_seen_tree_whole_cmd().get().tags.insert(tag).second) {
            lock_guard<mutex> lock(g_reads_mutex);
            g_tree_whole_reads->push_back({g_usage_command, tag});
        }
        compile_heap_keep(x);
    }
    return x;
}
/* `Lean.usageTreeWholeReads`: each `(command, tag)` row of `lean_usage_note_tree_whole`, in the order recorded. */
extern "C" LEAN_EXPORT obj_res lean_usage_tree_whole_reads() {
    lock_guard<mutex> lock(g_reads_mutex);
    size_t n = g_tree_whole_reads->size();
    object * r = lean_alloc_array(n, n);
    for (size_t i = 0; i < n; ++i) {
        object * row = lean_alloc_ctor(0, 2, 0);
        lean_ctor_set(row, 0, lean_box_uint64((*g_tree_whole_reads)[i].cmd));
        lean_ctor_set(row, 1, lean_box_uint64((*g_tree_whole_reads)[i].tag));
        lean_array_set_core(r, i, row);
    }
    return r;
}

/* The removal control of a keyed reader's record (LINUX-4034), a test switch read once at startup:
`LEAN_USAGE_READ_RECORD_OFF_TEST=<reader>[,<reader>...]` makes each reader it names record nothing of what it reads
(`Lean.readRecordOffTest`); a name it does not know stops the process. */
namespace {
// The readers of `LEAN_USAGE_READ_RECORD_OFF_TEST`, in the order of their numbers (`Lean.readRecordOffTest`).
char const * const g_read_record_readers[] = {
    "getMatchingSimpTheorems", "isErased", "isDeclToUnfold", "isLetDeclToUnfold", "getGlobalInstancesByKey"};
uint32_t const g_read_record_off_test = [] {
    char const * v = std::getenv("LEAN_USAGE_READ_RECORD_OFF_TEST");
    uint32_t bits = 0;
    if (v == nullptr) return bits;
    char const * p = v;
    while (*p != 0) {
        char const * end = std::strchr(p, ',');
        size_t len = end ? static_cast<size_t>(end - p) : std::strlen(p);
        bool known = false;
        for (unsigned i = 0; i < sizeof(g_read_record_readers) / sizeof(g_read_record_readers[0]); ++i) {
            if (std::strlen(g_read_record_readers[i]) == len && std::strncmp(g_read_record_readers[i], p, len) == 0) {
                bits |= 1u << i;
                known = true;
            }
        }
        if (!known) {
            std::fprintf(stderr, "LEAN_USAGE_READ_RECORD_OFF_TEST: unknown reader '%.*s'\n", static_cast<int>(len), p);
            std::abort();
        }
        p += len;
        if (*p == ',') ++p;
    }
    return bits;
}();
}
extern "C" LEAN_EXPORT uint8 lean_usage_read_record_off_test(uint8 reader) {
    return reader < 32 && ((g_read_record_off_test >> reader) & 1);
}
}
