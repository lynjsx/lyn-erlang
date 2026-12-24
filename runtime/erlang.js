// The Erlang & Lyn functions browser code can call, with Erlang/OTP & Lyn parity:
// lists:*, maps:*, string:*, binary:*, erlang:*, math:*,
// number_format, sprintf, json_encode, json_decode, z_index*, is_allowed, classes, and helpers.
// Each function is minified independently into dist/erlang.json so pages ship only the functions they call.
(({ php, global, entriesOf, fromEntries, isArrayLike, isNumericString, isPlainObject, keysOf, raw, setKey, toNumber, typeName, utf8Length, valuesOf, delKey, toJson, parseJson }) => {
  function erlRound(value, precision) {
    const p = precision || 0;
    const m = Math.pow(10, p);
    const x = Math.abs(value) * m;
    const pre = Number(x.toPrecision(15));
    const r = Math.floor(pre + 0.5) / m;
    return value < 0 ? -r : r;
  }

  function zState() {
    if (!global.__lynZ) {
      global.__lynZ = {
        layers: { base: 0, sticky: 100, dropdown: 200, overlay: 300, drawer: 400, modal: 500, popover: 600, toast: 700, tooltip: 800 },
        stacks: {},
      };
    }
    return global.__lynZ;
  }

  function lynPermissions() {
    if (Array.isArray(global.__lyn_permissions)) return global.__lyn_permissions;
    if (global.document && typeof global.document.querySelector === 'function') {
      const meta = global.document.querySelector('meta[name="lyn-permissions"]');
      if (meta) {
        try {
          const parsed = JSON.parse(meta.getAttribute('content') || '[]');
          if (Array.isArray(parsed)) return parsed;
        } catch {}
      }
    }
    return [];
  }

  function permMatches(grants, needed) {
    const n = String(needed || '').trim().toLowerCase();
    if (!n) return false;
    for (const rawGrant of grants) {
      const g = String(rawGrant || '').trim().toLowerCase();
      if (!g) continue;
      if (g === '*' || g === n) return true;
      if (g.endsWith('.*') && n.startsWith(g.slice(0, -1))) return true;
      if (g.endsWith(':*') && n.startsWith(g.slice(0, -1))) return true;
    }
    return false;
  }

  function safeKey(k) {
    const s = String(k);
    return s === '__proto__' || s === 'constructor' || s === 'prototype';
  }

  // What Erlang refuses is refused here too, with its reason for a catch and with words for the browser's console
  function refuse(reason, text) {
    throw Object.assign(new Error(text), { erl: ['error', reason] });
  }

  function kindOf(v) {
    if (v === null || v === undefined) return 'undefined';
    if (Array.isArray(v)) return 'a list';
    if (typeof v === 'string') return 'a text';
    if (typeof v === 'number') return 'a number';
    if (typeof v === 'boolean') return String(v);
    return typeof v === 'object' ? 'a map' : 'a ' + typeof v;
  }

  function needMap(m, name) {
    if (m !== null && typeof m === 'object' && !Array.isArray(m)) return m;
    return refuse(['badmap', m === undefined ? null : m], name + ' needs a map, but got ' + kindOf(m)
      + (Array.isArray(m) ? '. To add to a list write List ++ [Value].' : '.'));
  }

  /** A list; "" is one too in Erlang. */
  function needList(v, name, reason) {
    if (Array.isArray(v)) return v;
    if (v === '') return [];
    return refuse(reason || 'function_clause', name + ' needs a list, but got ' + kindOf(v)
      + (isPlainObject(v) ? '. To add a key to a map write Map#{Key => Value}; for a list of its pairs maps:to_list(Map).' : '.'));
  }

  // The order of a map's keys, as in src/lyn_maps.erl: whole numbers by size, then texts by their characters. A key is a
  // text here, whether it was a number, an atom or a binary.
  function keyCmp(a, b) {
    const whole = /^(0|-?[1-9]\d{0,18})$/;
    const x = whole.test(a), y = whole.test(b);
    if (x && y) return BigInt(a) < BigInt(b) ? -1 : BigInt(a) > BigInt(b) ? 1 : 0;
    if (x || y) return x ? -1 : 1;
    return erlCmp(String(a), String(b));
  }

  function inOrder(m) { return entriesOf(m).sort((a, b) => keyCmp(a[0], b[0])); }

  /** A map with the entries, its keys in order. */
  function mapOf(entries) {
    const all = new Map();
    for (const [k, v] of entries) if (!safeKey(k)) all.set(String(k), v);
    const out = {};
    for (const [k, v] of [...all].sort((a, b) => keyCmp(a[0], b[0]))) setKey(out, k, v);
    return out;
  }

  /** The value with the keys of every map in it in order. */
  function ordered(v) {
    const x = raw(v);
    if (Array.isArray(x)) return x.map(ordered);
    return isPlainObject(x) ? mapOf(entriesOf(x).map(([k, w]) => [k, ordered(w)])) : x;
  }

  function deepEq(a, b) {
    if (a === b) return true;
    if (a === null || b === null || a === undefined || b === undefined) return a == b; // (undefined is null here)
    if (typeof a !== 'object' || typeof b !== 'object') return false;
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    if (Array.isArray(a)) {
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!deepEq(a[i], b[i])) return false;
      return true;
    }
    const ka = keysOf(a), kb = keysOf(b);
    if (ka.length !== kb.length) return false;
    for (const k of ka) if (!Object.prototype.hasOwnProperty.call(b, k) || !deepEq(a[k], b[k])) return false;
    return true;
  }

  // Erlang's order of terms: number < atom < map < list (tuples are lists here) < binary. undefined is null, and an atom
  // other than true and false is a string here, so it is compared as one.
  function rank(v) {
    if (typeof v === 'number') return 0;
    if (v === null || v === undefined || typeof v === 'boolean') return 1;
    if (Array.isArray(v)) return 3;
    return typeof v === 'object' ? 2 : 4;
  }

  function erlCmp(a, b) {
    const ra = rank(a), rb = rank(b);
    if (ra !== rb) return ra - rb;
    if (ra === 0) return a - b;
    if (ra === 1) return erlCmp(a == null ? 'undefined' : String(a), b == null ? 'undefined' : String(b));
    if (ra === 3) {
      for (let i = 0; i < a.length && i < b.length; i++) {
        const c = erlCmp(a[i], b[i]);
        if (c !== 0) return c;
      }
      return a.length - b.length;
    }
    if (ra === 2) {
      const ka = keysOf(a).map(String).sort(erlCmp), kb = keysOf(b).map(String).sort(erlCmp);
      return ka.length - kb.length || erlCmp(ka, kb) || erlCmp(ka.map((k) => a[k]), kb.map((k) => b[k]));
    }
    if (a === b) return 0;
    const ca = Array.from(a), cb = Array.from(b);
    for (let i = 0; i < ca.length && i < cb.length; i++) {
      const d = ca[i].codePointAt(0) - cb[i].codePointAt(0);
      if (d !== 0) return d;
    }
    return ca.length - cb.length;
  }

  return {
    // --- Erlang Core & Operators
    erl_truthy(v) {
      return v !== false && v !== null && v !== undefined && v !== 'undefined' && v !== 'nil' && v !== '';
    },
    erl_eq(a, b) {
      return deepEq(a, b);
    },
    erl_neq(a, b) {
      return !deepEq(a, b);
    },
    erl_lt(a, b) { return erlCmp(a, b) < 0; },
    erl_le(a, b) { return erlCmp(a, b) <= 0; },
    erl_gt(a, b) { return erlCmp(a, b) > 0; },
    erl_ge(a, b) { return erlCmp(a, b) >= 0; },
    /** A guard that goes wrong doesn't hold. */
    erl_guard(test) {
      try { return test() === true; } catch (err) { if (err && err.erl) return false; throw err; }
    },
    erl_no_match(kind, value) {
      throw new Error(kind + (arguments.length > 1 ? ': no match for ' + toJson(raw(value)) : ''));
    },
    erl_error(reason) { throw Object.assign(new Error(toJson(raw(reason))), { erl: ['error', reason] }); },
    erl_throw(value) { throw Object.assign(new Error(toJson(raw(value))), { erl: ['throw', value] }); },
    erl_class(err) { return err && err.erl ? err.erl[0] : 'error'; },
    erl_reason(err) { return err && err.erl ? err.erl[1] : err && err.message !== undefined ? err.message : err; },
    erl_divide(a, b) {
      if (Number(b) === 0) php.erl_error('badarith');
      return a / b;
    },
    lyn_param(props, key) {
      return props !== null && typeof props === 'object' && Object.prototype.hasOwnProperty.call(props, key) ? props[key] : props;
    },
    erl_concat(a, b) {
      const sa = (a === null || a === undefined) ? '' : String(a);
      const sb = (b === null || b === undefined) ? '' : String(b);
      return sa + sb;
    },
    erl_list_concat(a, b) {
      if (typeof a === 'string' && typeof b === 'string') return a + b;
      if (Array.isArray(a) && a.length === 0) return b;
      const la = typeof a === 'string' && a !== '' ? [a] : needList(a, '++ (on its left)', 'badarg');
      const lb = typeof b === 'string' && b !== '' ? [b] : needList(b, '++ (on its right)', 'badarg');
      return la.concat(lb);
    },
    erl_list_sub(a, b) {
      const la = needList(a, '-- (on its left)', 'badarg').slice();
      for (const item of needList(b, '-- (on its right)', 'badarg')) {
        const idx = la.findIndex((x) => deepEq(x, item));
        if (idx !== -1) la.splice(idx, 1);
      }
      return la;
    },
    erl_cons(h, t) {
      return [h, ...needList(t, '[H | T] (its T)', 'badarg')];
    },
    erl_get(obj, key, defVal) {
      if (obj === null || obj === undefined) return defVal === undefined ? null : defVal;
      if (Array.isArray(obj) && typeof key === 'number' && Number.isInteger(key)) {
        const idx = key < 0 ? obj.length + key : key;
        return idx >= 0 && idx < obj.length ? obj[idx] : (defVal === undefined ? null : defVal);
      }
      if (safeKey(key)) return defVal === undefined ? null : defVal;
      const v = php.at(obj, key);
      return v === undefined ? (defVal === undefined ? null : defVal) : v;
    },
    /** obj#{key => value}; the keys in `exact` were written with := and have to be there. */
    erl_map_update(obj, patch, exact) {
      needMap(obj, 'Map#{Key => Value}');
      for (const k of exact || []) if (!php.maps_is_key(k, obj)) refuse(['badkey', k], 'Map#{Key := Value}: the map has no key ' + k + '. To add it write => instead of :=.');
      return mapOf([...entriesOf(obj), ...entriesOf(patch)]);
    },
    to_string(v) {
      if (v === null || v === undefined || v === 'undefined') return '';
      if (typeof v === 'boolean') return v ? 'true' : 'false';
      if (Array.isArray(v)) return php.iolist_to_binary(v);
      return typeof v === 'number' ? php.strval(v) : String(v);
    },
    iolist_to_binary(v) {
      if (v === null || v === undefined) return '';
      if (Array.isArray(v)) return v.map((x) => php.iolist_to_binary(x)).join('');
      return String(v);
    },
    integer_to_binary(v, base) { return Math.trunc(Number(v) || 0).toString(base || 10).toUpperCase(); },
    integer_to_list(v, base) { return Math.trunc(Number(v) || 0).toString(base || 10).toUpperCase(); },
    binary_to_integer(s, base) {
      const t = php.iolist_to_binary(s);
      if (!(base === undefined || base === 10 ? /^[+-]?\d+$/ : /^[+-]?[0-9a-z]+$/i).test(t) || Number.isNaN(parseInt(t, base || 10))) php.erl_error('badarg');
      return parseInt(t, base || 10);
    },
    list_to_integer(s, base) { return php.binary_to_integer(s, base); },
    float_to_binary(v, opts) {
      const n = Number(v) || 0;
      if (Array.isArray(opts)) {
        for (const o of opts) {
          if (Array.isArray(o) && o[0] === 'decimals') return n.toFixed(Math.max(0, Math.trunc(Number(o[1]) || 0)));
        }
      }
      return String(n);
    },
    binary_to_float(s) {
      if (!/^[+-]?\d+\.\d+(?:[eE][+-]?\d+)?$/.test(php.iolist_to_binary(s))) php.erl_error('badarg');
      return parseFloat(s);
    },
    atom_to_binary(a) { return a === null || a === undefined ? '' : String(a); },
    binary_to_atom(s) { return php.strval(s); },
    list_to_binary(v) { return php.iolist_to_binary(v); },
    binary_to_list(s) { return Array.from(php.strval(s)); },
    length(v) { return Array.isArray(v) ? v.length : php.erl_error('badarg'); },
    byte_size(s) { return typeof s === 'string' ? utf8Length(s) : php.erl_error('badarg'); },
    map_size(v) { return isPlainObject(v) ? keysOf(v).length : php.erl_error('badmap'); },
    tuple_size(v) { return Array.isArray(v) ? v.length : php.erl_error('badarg'); },
    element(n, tuple) { return Array.isArray(tuple) && Number.isInteger(n) && n > 0 && n <= tuple.length ? tuple[n - 1] : php.erl_error('badarg'); },
    hd(list) { return Array.isArray(list) && list.length ? list[0] : php.erl_error('badarg'); },
    tl(list) { return Array.isArray(list) && list.length ? list.slice(1) : php.erl_error('badarg'); },
    abs(v) { return Math.abs(Number(v) || 0); },
    round(v, p) { return erlRound(Number(v) || 0, p || 0); },
    trunc(v) { return Math.trunc(Number(v) || 0); },
    floor(v) { return Math.floor(Number(v) || 0); },
    ceil(v) { return Math.ceil(Number(v) || 0); },
    min(a, b) { return erlCmp(a, b) <= 0 ? a : b; },
    max(a, b) { return erlCmp(a, b) >= 0 ? a : b; },
    rem(a, b) { return Number.isInteger(a) && Number.isInteger(b) && b !== 0 ? (a % b) + 0 : php.erl_error('badarith'); },
    div(a, b) { return Number.isInteger(a) && Number.isInteger(b) && b !== 0 ? Math.trunc(a / b) + 0 : php.erl_error('badarith'); },
    is_binary(v) { return typeof v === 'string'; },
    is_integer(v) { return typeof v === 'number' && Number.isInteger(v); },
    is_float(v) { return typeof v === 'number' && !Number.isInteger(v); },
    is_number(v) { return typeof v === 'number' && !Number.isNaN(v); },
    is_boolean(v) { return typeof v === 'boolean'; },
    is_list(v) { return Array.isArray(v); },
    is_map(v) { return isPlainObject(v); },
    is_tuple(v) { return Array.isArray(v); },
    is_atom(v) { return typeof v === 'string' || typeof v === 'boolean' || v === null; },

    // --- lists:* (Erlang argument order: lists:map(Fun, List), lists:foldl(Fun, Acc0, List), etc.)
    lists_map(fn, col) { return needList(col, 'lists:map').map((v) => fn(v)); },
    lists_filter(fn, col) { return needList(col, 'lists:filter').filter((v) => php.erl_truthy(fn(v))); },
    lists_filtermap(fn, col) {
      const out = [];
      for (const v of needList(col, 'lists:filtermap')) {
        const r = fn(v);
        if (r === true) out.push(v);
        else if (Array.isArray(r) && r[0] === 'true') out.push(r[1]);
      }
      return out;
    },
    lists_foldl(fn, acc, col) {
      let cur = acc;
      for (const v of needList(col, 'lists:foldl')) cur = fn(v, cur);
      return cur;
    },
    lists_foldr(fn, acc, col) {
      let cur = acc;
      const list = needList(col, 'lists:foldr');
      for (let i = list.length - 1; i >= 0; i--) cur = fn(list[i], cur);
      return cur;
    },
    lists_any(fn, col) { return needList(col, 'lists:any').some((v) => php.erl_truthy(fn(v))); },
    lists_all(fn, col) { return needList(col, 'lists:all').every((v) => php.erl_truthy(fn(v))); },
    lists_member(item, col) { return needList(col, 'lists:member').some((v) => deepEq(v, item)); },
    lists_nth(n, col) {
      const list = needList(col, 'lists:nth');
      const i = Math.trunc(Number(n) || 1) - 1;
      return i >= 0 && i < list.length ? list[i] : null;
    },
    lists_nthtail(n, col) {
      return needList(col, 'lists:nthtail').slice(Math.max(0, Math.trunc(Number(n) || 0)));
    },
    lists_reverse(col, tail) {
      const rev = needList(col, 'lists:reverse').slice().reverse();
      return tail !== undefined ? rev.concat(needList(tail, 'lists:reverse')) : rev;
    },
    lists_sort(a, b) {
      const hasCmp = typeof a === 'function';
      const cmp = hasCmp ? a : null;
      const list = needList(hasCmp ? b : a, 'lists:sort').slice();
      if (cmp) return list.sort((x, y) => (php.erl_truthy(cmp(x, y)) ? -1 : 1));
      return list.sort(erlCmp);
    },
    lists_usort(a, b) {
      const sorted = php.lists_sort(a, b);
      const out = [];
      for (const v of sorted) {
        if (!out.length || !deepEq(out[out.length - 1], v)) out.push(v);
      }
      return out;
    },
    lists_zip(a, b) {
      const lb = needList(b, 'lists:zip');
      return needList(a, 'lists:zip').map((v, i) => [v, lb[i]]);
    },
    lists_keysort(n, col) {
      const i = Math.trunc(Number(n) || 1) - 1;
      return needList(col, 'lists:keysort').slice().sort((x, y) => erlCmp(x[i], y[i]));
    },
    lists_duplicate(n, v) { return new Array(Math.max(0, Math.trunc(Number(n) || 0))).fill(v); },
    lists_concat(col) { return needList(col, 'lists:concat').map((v) => php.to_string(v)).join(''); },
    lists_uniq(col) {
      const out = [];
      for (const v of needList(col, 'lists:uniq')) {
        if (!out.some((x) => deepEq(x, v))) out.push(v);
      }
      return out;
    },
    lists_flatten(col) { return needList(col, 'lists:flatten').flat(Infinity); },
    lists_append(a, b) {
      if (b !== undefined) return needList(a, 'lists:append').concat(needList(b, 'lists:append'));
      const out = [];
      for (const sub of needList(a, 'lists:append')) for (const v of needList(sub, 'lists:append')) out.push(v);
      return out;
    },
    lists_flatmap(fn, col) {
      const out = [];
      for (const v of needList(col, 'lists:flatmap')) for (const item of needList(fn(v), 'lists:flatmap')) out.push(item);
      return out;
    },
    lists_foreach(fn, col) {
      for (const v of needList(col, 'lists:foreach')) fn(v);
      return 'ok';
    },
    lists_sublist(col, startOrLen, maybeLen) {
      const list = needList(col, 'lists:sublist');
      if (maybeLen === undefined) return list.slice(0, Math.max(0, Math.trunc(Number(startOrLen) || 0)));
      const st = Math.max(0, Math.trunc(Number(startOrLen) || 1) - 1);
      return list.slice(st, st + Math.max(0, Math.trunc(Number(maybeLen) || 0)));
    },
    lists_last(col) { const list = needList(col, 'lists:last'); return list.length ? list[list.length - 1] : null; },
    lists_droplast(col) { const list = needList(col, 'lists:droplast'); return list.length ? list.slice(0, -1) : []; },
    lists_delete(item, col) {
      const list = needList(col, 'lists:delete').slice();
      const idx = list.findIndex((x) => deepEq(x, item));
      if (idx !== -1) list.splice(idx, 1);
      return list;
    },
    lists_sum(col) { let s = 0; for (const v of needList(col, 'lists:sum')) s += Number(v) || 0; return s; },
    lists_min(col) {
      const list = needList(col, 'lists:min');
      if (!list.length) return null;
      let m = list[0];
      for (let i = 1; i < list.length; i++) if (erlCmp(list[i], m) < 0) m = list[i];
      return m;
    },
    lists_max(col) {
      const list = needList(col, 'lists:max');
      if (!list.length) return null;
      let m = list[0];
      for (let i = 1; i < list.length; i++) if (erlCmp(list[i], m) > 0) m = list[i];
      return m;
    },
    lists_seq(from, to, incr) {
      const step = incr === undefined ? 1 : Math.trunc(Number(incr) || 1);
      const out = [];
      if (step > 0) for (let i = Math.trunc(from); i <= Math.trunc(to); i += step) out.push(i);
      else if (step < 0) for (let i = Math.trunc(from); i >= Math.trunc(to); i += step) out.push(i);
      return out;
    },
    lists_join(sep, col) {
      return needList(col, 'lists:join').map((v) => (v === null || v === undefined ? '' : String(v))).join(php.strval(sep));
    },
    lists_enumerate(a, b) {
      const hasIdx = b !== undefined;
      const start = hasIdx ? Math.trunc(Number(a) || 1) : 1;
      const list = needList(hasIdx ? b : a, 'lists:enumerate');
      return list.map((v, i) => [start + i, v]);
    },
    lists_search(fn, col) {
      for (const v of needList(col, 'lists:search')) if (php.erl_truthy(fn(v))) return ['value', v];
      return false;
    },
    lists_keyfind(key, n, col) {
      const idx = Math.trunc(Number(n) || 1) - 1;
      for (const v of needList(col, 'lists:keyfind')) {
        if (Array.isArray(v) && deepEq(v[idx], key)) return v;
      }
      return false;
    },
    lists_partition(fn, col) {
      const yes = [], no = [];
      for (const v of needList(col, 'lists:partition')) (php.erl_truthy(fn(v)) ? yes : no).push(v);
      return [yes, no];
    },

    // --- maps:* (Erlang argument order: maps:get(Key, Map, Default), maps:put(Key, Val, Map), etc.)
    maps_get(k, m, ...def) {
      needMap(m, 'maps:get');
      if (!safeKey(k)) {
        const v = php.at(m, k);
        if (v !== undefined && (v !== null || php.maps_is_key(k, m))) return v;
      }
      return def.length ? def[0] : refuse(['badkey', k], 'maps:get: the map has no key ' + k + '. With maps:get(Key, Map, Default) it can be missing.');
    },
    maps_put(k, v, m) { return mapOf([...entriesOf(needMap(m, 'maps:put')), [k, v]]); },
    maps_remove(k, m) { return mapOf(entriesOf(needMap(m, 'maps:remove')).filter(([x]) => String(x) !== String(k))); },
    maps_find(k, m) { return php.maps_is_key(k, needMap(m, 'maps:find')) ? ['ok', m[String(k)]] : 'error'; },
    maps_map(fn, m) { return mapOf(inOrder(needMap(m, 'maps:map')).map(([k, v]) => [k, fn(k, v)])); },
    maps_filter(fn, m) { return mapOf(inOrder(needMap(m, 'maps:filter')).filter(([k, v]) => fn(k, v) === true)); },
    maps_fold(fn, acc, m) {
      let cur = acc;
      for (const [k, v] of inOrder(needMap(m, 'maps:fold'))) cur = fn(k, v, cur);
      return cur;
    },
    maps_new() { return {}; },
    maps_merge(a, b) { return mapOf([...entriesOf(needMap(a, 'maps:merge')), ...entriesOf(needMap(b, 'maps:merge'))]); },
    maps_keys(m) { return inOrder(needMap(m, 'maps:keys')).map(([k]) => k); },
    maps_values(m) { return inOrder(needMap(m, 'maps:values')).map(([, v]) => v); },
    maps_is_key(k, m) {
      return Object.prototype.hasOwnProperty.call(needMap(m, 'maps:is_key'), String(k)) && !safeKey(k);
    },
    maps_size(m) { return php.map_size(m); },
    maps_with(ks, m) {
      const keep = new Set(needList(ks, 'maps:with (for the keys)').map(String));
      return mapOf(entriesOf(needMap(m, 'maps:with')).filter(([k]) => keep.has(String(k))));
    },
    maps_without(ks, m) {
      const drop = new Set(needList(ks, 'maps:without (for the keys)').map(String));
      return mapOf(entriesOf(needMap(m, 'maps:without')).filter(([k]) => !drop.has(String(k))));
    },
    maps_update_with(k, fn, ...rest) {
      const m = needMap(rest[rest.length - 1], 'maps:update_with');
      if (php.maps_is_key(k, m)) return php.maps_put(k, fn(m[String(k)]), m);
      return rest.length > 1 ? php.maps_put(k, rest[0], m) : refuse(['badkey', k], 'maps:update_with: the map has no key ' + k + '. Give a first value: maps:update_with(Key, Fun, First, Map).');
    },
    maps_to_list(m) { return inOrder(needMap(m, 'maps:to_list')); },
    maps_from_list(pairs) {
      return mapOf(needList(pairs, 'maps:from_list').map((p) => (Array.isArray(p) && p.length === 2 ? p : refuse('badarg', 'maps:from_list needs pairs: {Key, Value}'))));
    },

    // --- string:* & binary:*
    string_trim(s, dir) {
      const str = php.strval(s);
      if (dir === 'leading') return str.replace(/^\s+/, '');
      if (dir === 'trailing') return str.replace(/\s+$/, '');
      return str.trim();
    },
    string_uppercase(s) { return php.strval(s).toUpperCase(); },
    string_lowercase(s) { return php.strval(s).toLowerCase(); },
    string_titlecase(s) {
      const str = php.strval(s);
      return str.length ? str[0].toUpperCase() + str.slice(1).toLowerCase() : '';
    },
    string_length(s) { return Array.from(php.strval(s)).length; },
    string_find(h, n, dir) {
      const hs = php.strval(h), ns = php.strval(n);
      if (ns === '') return hs;
      const idx = dir === 'trailing' ? hs.lastIndexOf(ns) : hs.indexOf(ns);
      return idx === -1 ? 'nomatch' : hs.slice(idx);
    },
    string_prefix(s, pre) {
      const str = php.strval(s), p = php.strval(pre);
      return str.startsWith(p) ? str.slice(p.length) : 'nomatch';
    },
    string_split(s, pat, where) {
      const str = php.strval(s), p = php.strval(pat);
      if (p === '') return [str];
      if (where === 'all') return str.split(p);
      const idx = where === 'trailing' ? str.lastIndexOf(p) : str.indexOf(p);
      return idx === -1 ? [str] : [str.slice(0, idx), str.slice(idx + p.length)];
    },
    string_replace(s, pat, repl, where) {
      const str = php.strval(s), p = php.strval(pat), r = php.strval(repl);
      if (p === '') return str;
      if (where === 'all') return str.split(p).join(r);
      const idx = where === 'trailing' ? str.lastIndexOf(p) : str.indexOf(p);
      return idx === -1 ? str : str.slice(0, idx) + r + str.slice(idx + p.length);
    },
    string_slice(s, start, len) {
      const chars = Array.from(php.strval(s));
      const st = Math.max(0, Math.trunc(Number(start) || 0));
      if (len === undefined || len === null) return chars.slice(st).join('');
      return chars.slice(st, st + Math.max(0, Math.trunc(Number(len) || 0))).join('');
    },
    string_reverse(s) { return Array.from(php.strval(s)).reverse().join(''); },
    string_pad(s, len, dir, ch) {
      const str = php.strval(s);
      const w = Math.max(0, Math.trunc(Number(len) || 0));
      const pad = ch === undefined ? ' ' : php.strval(ch);
      if (dir === 'leading') return str.padStart(w, pad);
      return str.padEnd(w, pad);
    },
    string_equal(a, b, ignoreCase) {
      const sa = php.strval(a), sb = php.strval(b);
      return ignoreCase ? sa.toLowerCase() === sb.toLowerCase() : sa === sb;
    },
    string_to_integer(s) {
      const m = /^[+-]?\d+/.exec(php.strval(s));
      return m ? [parseInt(m[0], 10), php.strval(s).slice(m[0].length)] : ['error', 'no_integer'];
    },
    string_to_float(s) {
      const m = /^[+-]?\d+\.\d+(?:[eE][+-]?\d+)?/.exec(php.strval(s));
      return m ? [parseFloat(m[0]), php.strval(s).slice(m[0].length)] : ['error', 'no_float'];
    },
    string_is_empty(s) { return s === '' || (Array.isArray(s) && s.length === 0); },
    binary_split(s, pat, opts) {
      const str = php.strval(s), p = php.strval(pat);
      const isGlobal = Array.isArray(opts) && opts.includes('global');
      const trimAll = Array.isArray(opts) && opts.includes('trim_all');
      let parts = isGlobal ? str.split(p) : php.string_split(str, p);
      if (trimAll) parts = parts.filter((x) => x !== '');
      return parts;
    },
    binary_replace(s, pat, repl, opts) {
      const isGlobal = Array.isArray(opts) && opts.includes('global');
      return php.string_replace(s, pat, repl, isGlobal ? 'all' : 'leading');
    },
    binary_match(s, pat) {
      const idx = php.strval(s).indexOf(php.strval(pat));
      return idx === -1 ? 'nomatch' : [idx, php.strval(pat).length];
    },
    binary_part(s, pos, len) { return php.string_slice(s, pos, len); },
    binary_copy(s, n) { return php.strval(s).repeat(Math.max(0, Math.trunc(Number(n) || 0))); },
    math_sqrt(x) { return Math.sqrt(Number(x) || 0); },
    math_pow(a, b) { return Math.pow(Number(a) || 0, Number(b) || 0); },
    math_log(x) { return Math.log(Number(x) || 1); },
    math_floor(x) { return Math.floor(Number(x) || 0); },
    math_ceil(x) { return Math.ceil(Number(x) || 0); },

    // --- Lyn Convenience & Formatting Helpers
    classes(list) {
      const out = [];
      for (const item of Array.isArray(list) ? list : list === null || list === undefined ? [] : [list]) {
        if (!item) continue;
        if (typeof item === 'string') {
          const t = item.trim();
          if (t) out.push(t);
        } else if (Array.isArray(item) && item.length === 2) {
          if (php.erl_truthy(item[1])) out.push(String(item[0]));
        } else if (isPlainObject(item)) {
          for (const [k, v] of inOrder(item)) if (php.erl_truthy(v)) out.push(k);
        }
      }
      return out.join(' ');
    },
    str_contains(h, n) { return php.strval(h).includes(php.strval(n)); },
    str_starts_with(h, n) { return php.strval(h).startsWith(php.strval(n)); },
    str_ends_with(h, n) { return php.strval(h).endsWith(php.strval(n)); },
    trim(s) { return php.strval(s).trim(); },
    strtolower(s) { return php.strval(s).toLowerCase(); },
    strtoupper(s) { return php.strval(s).toUpperCase(); },
    strlen(s) { return utf8Length(php.strval(s)); },
    sprintf(format, ...args) {
      let i = 0;
      return php.strval(format).replace(/%([-+0 #]*)(\d+)?(?:\.(\d+))?([dfsxXoq%])/g, (_, flags, width, prec, conv) => {
        if (conv === '%') return '%';
        const v = args[i++];
        let out;
        if (conv === 'd') out = String(Math.trunc(Number(v) || 0));
        else if (conv === 'f') out = (Number(v) || 0).toFixed(prec !== undefined ? Number(prec) : 6);
        else if (conv === 'x') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16);
        else if (conv === 'X') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16).toUpperCase();
        else if (conv === 'o') out = (Math.trunc(Number(v) || 0) >>> 0).toString(8);
        else if (conv === 'q') out = JSON.stringify(php.strval(v));
        else {
          out = php.strval(v);
          if (prec !== undefined) out = out.slice(0, Number(prec));
        }
        if (width) {
          const w = Number(width);
          const padChar = flags.includes('0') && !flags.includes('-') ? '0' : ' ';
          if (out.length < w) {
            const pad = padChar.repeat(w - out.length);
            out = flags.includes('-') ? out + pad : pad + out;
          }
        }
        return out;
      });
    },
    number_format(num, decimals, decPoint, thousandsSep) {
      const d = Math.max(0, php.intval(decimals === undefined ? 0 : decimals));
      const dp = decPoint === undefined ? '.' : php.strval(decPoint);
      const ts = thousandsSep === undefined ? ',' : php.strval(thousandsSep);
      const rounded = erlRound(Number(num) || 0, d);
      const neg = rounded < 0 ? '-' : '';
      const fixed = Math.abs(rounded).toFixed(d);
      const [intPart, fracPart] = fixed.split('.');
      const grouped = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, ts);
      return neg + grouped + (fracPart !== undefined ? dp + fracPart : '');
    },
    json_encode(v) { return toJson(ordered(v)); },
    json_decode(s) {
      try { return parseJson(php.strval(s)); } catch { return null; }
    },
    rawurlencode(s) {
      return encodeURIComponent(php.strval(s)).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
    },
    escape_html(s) {
      return php.strval(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' }[c]));
    },
    slugify(s) { return php.strval(s).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'general'; },
    humanize(s) {
      return php.strval(s).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_.-]+/g, ' ').trim()
        .replace(/\b\w/g, (c) => c.toUpperCase());
    },
    e_value(e) { return e && e.target ? (e.target.value ?? '') : ''; },
    e_checked(e) { return Boolean(e && e.target && e.target.checked); },
    e_key(e) { return e ? (e.key ?? '') : ''; },
    e_prevent(e) { if (e && typeof e.preventDefault === 'function') e.preventDefault(); return null; },
    e_stop(e) { if (e && typeof e.stopPropagation === 'function') e.stopPropagation(); return null; },

    // --- Z-Index layer manager (SSR + Browser parity)
    z_index(layer, offset) {
      const st = zState();
      const key = String(layer || 'base');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      return base + Math.trunc(Number(offset) || 0);
    },
    z_index_next(layer) {
      const st = zState();
      const key = String(layer || 'modal');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      const stack = st.stacks[key] || (st.stacks[key] = []);
      const top = stack.length ? Math.max(...stack) : base;
      const val = top + 1;
      stack.push(val);
      return val;
    },
    z_index_current(layer) {
      const st = zState();
      const key = String(layer || 'modal');
      const base = Object.prototype.hasOwnProperty.call(st.layers, key) ? st.layers[key] : 0;
      const stack = st.stacks[key] || [];
      return stack.length ? Math.max(...stack) : base;
    },
    z_index_release(layer, value) {
      const st = zState();
      const key = String(layer || 'modal');
      const stack = st.stacks[key];
      if (!Array.isArray(stack)) return false;
      const idx = stack.lastIndexOf(Math.trunc(Number(value)));
      if (idx === -1) return false;
      stack.splice(idx, 1);
      return true;
    },

    // --- Granular RBAC Permission Objects (SSR + Browser parity)
    is_allowed(permission) {
      const grants = lynPermissions();
      if (!grants.length) return false;
      const parts = String(permission || '').split(/[|,]+/).map((p) => p.trim()).filter(Boolean);
      return parts.some((p) => permMatches(grants, p));
    },
    can(permission) { return php.is_allowed(permission); },
    isAllowed(permission) { return php.is_allowed(permission); },
  };
});
