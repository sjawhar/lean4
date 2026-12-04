/*
Copyright (c) 2015 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.

Author: Leonardo de Moura
*/
#include "runtime/interrupt.h"
#include "runtime/flet.h"
#include "kernel/equiv_manager.h"

namespace lean {
auto equiv_manager::mk_node() -> node_ref {
    node_ref r = m_nodes.size();
    node n;
    n.m_parent = r;
    n.m_rank   = 0;
    m_nodes.push_back(n);
    return r;
}

auto equiv_manager::find(node_ref n) -> node_ref {
    while (true) {
        node_ref p = m_nodes[n].m_parent;
        if (p == n)
            return p;
        n = p;
    }
}

void equiv_manager::merge(node_ref n1, node_ref n2) {
    node_ref r1 = find(n1);
    node_ref r2 = find(n2);
    if (r1 != r2) {
        node & ref1 = m_nodes[r1];
        node & ref2 = m_nodes[r2];
        if (ref1.m_rank < ref2.m_rank) {
            ref1.m_parent = r2;
        } else if (ref1.m_rank > ref2.m_rank) {
            ref2.m_parent = r1;
        } else {
            ref2.m_parent = r1;
            ref1.m_rank++;
        }
    }
}

auto equiv_manager::to_node(expr const & e) -> node_ref {
    auto it = m_to_node.find(e);
    if (it != m_to_node.end())
        return it->second;
    node_ref r = mk_node();
    m_to_node.insert(mk_pair(e, r));
    return r;
}

/* The bit of hash `h` in a filter of `words` 64-bit words (a power of two). The hash is mixed first, so that hashes
   that differ only in their high bits do not share a bit. */
static size_t joined_bit(unsigned h, size_t words) {
    uint32_t x = h * 0x9E3779B1u;
    x ^= x >> 16;
    return x & (64 * words - 1);
}

static void set_bit(std::vector<uint64_t> & bits, unsigned h) {
    size_t i = joined_bit(h, bits.size());
    bits[i / 64] |= uint64_t(1) << (i % 64);
}

bool equiv_manager::maybe_joined(unsigned h) const {
    if (m_joined.empty())
        return false;
    size_t i = joined_bit(h, m_joined.size());
    return (m_joined[i / 64] >> (i % 64)) & 1;
}

/* Set the bit of `h` in the filter, and first double the filter until it has eight bits for each recorded hash. The
   larger filter is filled before it replaces the old one, so a throw leaves the filter as it was, or, from the
   `push_back`, a bit that no recorded hash needs, which costs only a lookup. */
void equiv_manager::record_joined(unsigned h) {
    size_t want = 8 * (m_joined_hashes.size() + 1);
    if (64 * m_joined.size() < want) {
        size_t words = m_joined.empty() ? 64 : 2 * m_joined.size();
        while (64 * words < want)
            words *= 2;
        std::vector<uint64_t> bits(words, 0);
        for (unsigned k : m_joined_hashes)
            set_bit(bits, k);
        m_joined.swap(bits);
    }
    set_bit(m_joined, h);
    m_joined_hashes.push_back(h);
}

/* Whether `a` and `b` are in one class. The class of a term whose bit is clear in `m_joined` is its node alone, and
   that node is shared only by the terms `==` to it, which `is_equiv_core` finds without a lookup. So the pair is
   looked up only when both bits are set, and the lookup adds no node. */
bool equiv_manager::same_class(expr const & a, expr const & b) {
    if (!maybe_joined(hash(a)) || !maybe_joined(hash(b)))
        return false;
    auto it_a = m_to_node.find(a);
    if (it_a == m_to_node.end())
        return false;
    auto it_b = m_to_node.find(b);
    return it_b != m_to_node.end() && find(it_a->second) == find(it_b->second);
}

/* Merge the classes of `a` and `b`. Each term of a class of more than one member already has its bit set in
   `m_joined`, so the bits of `a` and `b` are the only ones a merge needs. They are recorded before the merge: a throw
   then leaves no class of more than one member without its bits, and an extra bit costs only a lookup. */
void equiv_manager::join(expr const & a, expr const & b) {
    node_ref r1 = find(to_node(a));
    node_ref r2 = find(to_node(b));
    if (r1 == r2)
        return;
    record_joined(hash(a));
    record_joined(hash(b));
    merge(r1, r2);
}

/* The walk gives the answers of upstream's walk before #14806 with two changes. The classes are looked up before
   the hash test, so a pair that `is_def_eq` proved is found also when its terms hash differently. And a subterm gets
   a node only when the walk merges it: a pair of equal hashes is first compared with `==`, which is what sharing one
   node meant, and a pair is looked up only through `same_class`. */
bool equiv_manager::is_equiv_core(expr const & a, expr const & b) {
    if (is_eqp(a, b))                      return true;
    if (is_bvar(a) && is_bvar(b))          return bvar_idx(a) == bvar_idx(b);
    if (same_class(a, b))                  return true;
    if (hash(a) == hash(b)) {
        if (a == b)                        return true;
    } else if (m_use_hash) {
        return false;
    }
    // fall back to structural equality
    if (a.kind() != b.kind())
        return false;
    check_system("expression equivalence test");
    bool result = false;
    switch (a.kind()) {
    case expr_kind::BVar:
        lean_unreachable(); // LCOV_EXCL_LINE
    case expr_kind::Const:
        result =
            const_name(a) == const_name(b) &&
            compare(const_levels(a), const_levels(b), [](level const & l1, level const & l2) { return l1 == l2; });
        break;
    case expr_kind::MVar:
        result = mvar_name(a) == mvar_name(b);
        break;
    case expr_kind::FVar:
        result = fvar_name(a) == fvar_name(b);
        break;
    case expr_kind::App:
        result =
            is_equiv_core(app_fn(a), app_fn(b)) &&
            is_equiv_core(app_arg(a), app_arg(b));
        break;
    case expr_kind::Lambda: case expr_kind::Pi:
        result =
            is_equiv_core(binding_domain(a), binding_domain(b)) &&
            is_equiv_core(binding_body(a), binding_body(b));
        break;
    case expr_kind::Sort:
        result = sort_level(a) == sort_level(b);
        break;
    case expr_kind::Lit:
        result = lit_value(a) == lit_value(b);
        break;
    case expr_kind::MData:
        result = is_equiv_core(mdata_expr(a), mdata_expr(b));
        break;
    case expr_kind::Proj:
        result = proj_sname(a) == proj_sname(b) && proj_idx(a) == proj_idx(b) &&
            is_equiv_core(proj_expr(a), proj_expr(b));
        break;
    case expr_kind::Let:
        result =
            is_equiv_core(let_type(a), let_type(b)) &&
            is_equiv_core(let_value(a), let_value(b)) &&
            is_equiv_core(let_body(a), let_body(b));
        break;
    }
    if (result)
        join(a, b);
    return result;
}

bool equiv_manager::is_equiv(expr const & a, expr const & b, bool use_hash) {
    flet<bool> set(m_use_hash, use_hash);
    return is_equiv_core(a, b);
}

/* A pair of `==` terms already shares one node, so recording it would only add that node (`==` compares the
   pointers and the hashes first). */
void equiv_manager::add_equiv(expr const & e1, expr const & e2) {
    if (e1 == e2)
        return;
    join(e1, e2);
}
}
