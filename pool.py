#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
KeyPool —— 自建 keybox 密钥池

流程：采集公开 keybox 源 -> 解析 XML / 验证证书链到 Google 官方根 / 检查有效期 /
      对照 Google 吊销列表 -> 去重合并 -> 输出 catalog.json + latest.json + keys/*.xml

用法:
  python pool.py build --out site
  python pool.py build --out site --crl-file status.json      # 本地吊销列表(离线/测试)
  python pool.py build --out site --base-url https://raw.githubusercontent.com/<user>/<repo>/main/site
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.x509.oid import ObjectIdentifier

UA = "Mozilla/5.0 (Linux; Android 15) KeyPool/1.0"
LONIX_BASE = "https://lonixbox.xyz/kb"
RAWIN_BASE = "https://rawbin.dpejoh.com"
KP_REPOS = [
    "https://raw.githubusercontent.com/wangyishanjiadao/kp-keybox/main",
    "https://raw.githubusercontent.com/brunorezende923758934-coder/kp-keybox/main",
]
YURI_KEY = "https://raw.githubusercontent.com/Yurii0307/yurikey/main/key"
CRL_URL = "https://android.googleapis.com/attestation/status"

# rawbin.dpejoh.com 的混淆表（与它的官方脚本一致：tr S2 S1 后再 base64）
RAWIN_S1 = "PD94bWwgdmVyc2lvj0iMSIBNZGuzRLTKCEtXakH6r3ex5YAFJhO18+UoQnspq"
RAWIN_S2 = "vWGFVYOt8pPw0BshKj+3lydrmciS5UCxgnXfkMa/LEbDJH1oqz67uTINA2RQ9"
_RAWIN_TRANS = str.maketrans(RAWIN_S2, RAWIN_S1)

# 认可的官方根（根证书 subject 里包含其中之一即可）
OFFICIAL_ROOT_HINTS = (
    "Key Attestation CA1",
    "Key Attestation CA2",
    "Key Attestation CA3",
    "f92009e853b6b045",
)

ATTEST_OID = ObjectIdentifier("1.3.6.1.4.1.11129.2.1.17")
RKP_INFO_OID = ObjectIdentifier("1.3.6.1.4.1.11129.2.1.30")

BOOT_STATE = {0: "green", 1: "orange", 2: "yellow", 3: "red"}

# KeyDescription / AuthorizationList 里的 context tag 编号
TAG_STRING = {
    702: "brand",
    703: "device",
    704: "product",
    705: "serial",
    706: "imei",
    707: "meid",
    708: "manufacturer",
    709: "model",
    713: "second_imei",
}

PEM_RE = re.compile(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", re.S)
KEYBLOCK_RE = re.compile(r'<Key\s+algorithm="([^"]+)"[^>]*>(.*?)</Key>', re.S)


# --------------------------------------------------------------------------- #
# 网络
# --------------------------------------------------------------------------- #
def http_get(url: str, timeout: int = 25, retries: int = 1) -> bytes:
    last = None
    for _ in range(retries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "*/*"})
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except Exception as exc:  # noqa: BLE001
            last = exc
            time.sleep(0.5)
    raise last  # type: ignore[misc]


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def parse_hint_dt(s: str):
    """解析各源给的到期时间字符串（'2027-01-08 05:52' / '2026-12-30T06:55:29Z'），返回 UTC datetime 或 None。"""
    if not s:
        return None
    s = s.strip().replace("Z", "")
    for fmt in ("%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M", "%Y-%m-%d"):
        try:
            return datetime.strptime(s[: len(fmt) + 2].strip(), fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            continue
    return None


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --------------------------------------------------------------------------- #
# 采集各源（只收集候选元数据，下载/校验统一在后面做）
# --------------------------------------------------------------------------- #
def _cand(source, version, url, kind, sha_hint=None, vendor_hint=None, expires_hint=None):
    return {
        "source": source,
        "version": str(version),
        "url": url,
        "kind": kind,
        "sha_hint": sha_hint or None,
        "vendor_hint": vendor_hint or None,
        "expires_hint": expires_hint or None,
    }


def gather_lonix(now: datetime, errors: list) -> list:
    out = []
    try:
        hist = json.loads(http_get(f"{LONIX_BASE}/history.json"))
        for it in hist.get("items", []):
            exp = parse_hint_dt(it.get("expires") or "")
            if exp and exp <= now:
                continue
            fn, ver = it.get("file"), it.get("version")
            if fn and ver:
                out.append(_cand("lonix", ver, f"{LONIX_BASE}/{fn}", "xml", it.get("sha256"), None, it.get("expires")))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"lonix history: {exc}")
    try:
        lat = json.loads(http_get(f"{LONIX_BASE}/latest.json"))
        if lat.get("url") and lat.get("version"):
            out.append(_cand("lonix", lat["version"], lat["url"], "xml", lat.get("sha256"), None, lat.get("expires")))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"lonix latest: {exc}")
    return out


def gather_rawin(now: datetime, errors: list) -> list:
    out = []
    try:
        cat = json.loads(http_get(f"{RAWIN_BASE}/catalog"))
        for e in cat.get("entries", []):
            if not e.get("rkp") or e.get("revoked") or e.get("softbanned"):
                continue
            exp = parse_hint_dt(e.get("expires_at") or "")
            if not exp or exp <= now:
                continue
            src, ver = e.get("source"), e.get("version")
            if not src or not ver:
                continue
            out.append(_cand(
                "rawin", f"{src}/{ver}", f"{RAWIN_BASE}/key/{src}/{ver}", "rawin",
                None, None, e.get("expires_at"),
            ))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"rawbin: {exc}")
    return out


def gather_kp(now: datetime, errors: list) -> list:
    out = []
    index_text = None
    base = None
    for repo in KP_REPOS:
        try:
            index_text = http_get(f"{repo}/index.txt").decode("utf-8", "replace")
            base = repo
            break
        except Exception as exc:  # noqa: BLE001
            errors.append(f"kp-keybox {repo}: {exc}")
    if not index_text:
        return out
    for line in index_text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or line.startswith("default="):
            continue
        cols = line.split("|")
        if len(cols) < 8:
            continue
        pid, label, _aliases, keyrel, _metarel, ver, exp_s, _serial = cols[:8]
        exp = parse_hint_dt(exp_s)
        if exp and exp <= now:
            continue
        out.append(_cand("kp-keybox", f"{pid}/{ver}", f"{base}/{keyrel}", "b64", None, label.split(" ")[0], exp_s))
    return out


def gather_yuri(now: datetime, errors: list) -> list:
    try:
        return [_cand("yurikey", "yuri-latest", YURI_KEY, "b64")]
    except Exception as exc:  # noqa: BLE001
        errors.append(f"yurikey: {exc}")
        return []


# --------------------------------------------------------------------------- #
# 解码
# --------------------------------------------------------------------------- #
def decode_payload(raw: bytes, kind: str) -> bytes:
    if kind == "xml":
        return raw
    if kind == "b64":
        txt = re.sub(r"\s+", "", raw.decode("latin-1"))
        return base64.b64decode(txt)
    if kind == "rawin":
        txt = raw.decode("latin-1").translate(_RAWIN_TRANS)
        txt = re.sub(r"\s+", "", txt)
        return base64.b64decode(txt)
    raise ValueError(f"unknown kind {kind}")


def decode_att_string(val: bytes) -> str:
    """attestationId* 是 EXPLICIT OCTET_STRING（多数版本里面还套一层 DER 字符串）。"""
    try:
        _cls, _cons, inner_tag, cs, ce = tlv(val, 0)
        if ce == len(val) and inner_tag in (0x0C, 0x13, 0x16, 0x04, 0x0A):
            return val[cs:ce].decode("utf-8", "replace").strip("\x00")
    except Exception:  # noqa: BLE001
        pass
    try:
        return val.decode("utf-8").strip("\x00")
    except Exception:  # noqa: BLE001
        return val.hex()


def decode_att_int(val: bytes):
    try:
        _cls, _cons, _tag, cs, ce = tlv(val, 0)
        return int.from_bytes(val[cs:ce], "big", signed=False)
    except Exception:  # noqa: BLE001
        return None


def decode_att_bool(val: bytes):
    try:
        _cls, _cons, _tag, cs, ce = tlv(val, 0)
        return any(b != 0 for b in val[cs:ce])
    except Exception:  # noqa: BLE001
        return None


# --------------------------------------------------------------------------- #
# 最小 DER/TLV 解析
# --------------------------------------------------------------------------- #
def tlv(data: bytes, pos: int):
    b = data[pos]
    cons = (b >> 5) & 1
    tag = b & 0x1F
    pos += 1
    if tag == 0x1F:
        tag = 0
        while True:
            c = data[pos]
            pos += 1
            tag = (tag << 7) | (c & 0x7F)
            if not (c & 0x80):
                break
    ln = data[pos]
    pos += 1
    if ln & 0x80:
        n = ln & 0x7F
        ln = int.from_bytes(data[pos : pos + n], "big")
        pos += n
    return 0, cons, tag, pos, pos + ln


def _walk_authlist(blob: bytes):
    """AuthorizationList ::= SEQUENCE OF (context-tag, value)"""
    out = {}
    pos = 0
    end = len(blob)
    while pos < end:
        _cls, _cons, tag, cs, ce = tlv(blob, pos)
        pos = ce
        out.setdefault(tag, blob[cs:ce])
    return out


def parse_attestation(leaf) -> dict:
    info = {}
    try:
        ext = leaf.extensions.get_extension_for_oid(ATTEST_OID)
    except Exception:  # noqa: BLE001
        return info
    der = ext.value.value
    try:
        _cls, _cons, _tag, cs, ce = tlv(der, 0)
        fields = []
        p = cs
        while p < ce:
            _c, _k, t, s, e = tlv(der, p)
            fields.append((t, der[s:e]))
            p = e
        merged = {}
        for idx in (6, 7):  # softwareEnforced, teeEnforced
            if idx < len(fields):
                for tag, val in _walk_authlist(fields[idx][1]).items():
                    merged.setdefault(tag, val)
        for tag, name in TAG_STRING.items():
            if tag in merged:
                info[name] = decode_att_string(merged[tag])
        if 718 in merged:
            bs = decode_att_int(merged[718])
            info["boot_state"] = BOOT_STATE.get(bs, str(bs))
        if 719 in merged:
            info["device_locked"] = decode_att_bool(merged[719])
        if 710 in merged:
            info["vendor_patch"] = decode_att_int(merged[710])
        if 711 in merged:
            info["boot_patch"] = decode_att_int(merged[711])
    except Exception as exc:  # noqa: BLE001
        info["_error"] = f"attestation 解析失败: {exc}"
    return info


def cbor_decode(data: bytes, pos: int = 0):
    """最小 CBOR 解码（整数/字节串/文本串/数组/map），够解 RKP .30 扩展就行。"""
    b = data[pos]
    pos += 1
    major, add = b >> 5, b & 0x1F
    if add < 24:
        val = add
    elif add == 24:
        val = data[pos]
        pos += 1
    elif add == 25:
        val = int.from_bytes(data[pos : pos + 2], "big")
        pos += 2
    elif add == 26:
        val = int.from_bytes(data[pos : pos + 4], "big")
        pos += 4
    elif add == 27:
        val = int.from_bytes(data[pos : pos + 8], "big")
        pos += 8
    else:
        raise ValueError(f"CBOR 长度字段不支持: {add}")
    if major == 0:
        return val, pos
    if major == 1:
        return -1 - val, pos
    if major == 2:
        return data[pos : pos + val], pos + val
    if major == 3:
        return data[pos : pos + val].decode("utf-8", "replace"), pos + val
    if major == 4:
        items = []
        for _ in range(val):
            v, pos = cbor_decode(data, pos)
            items.append(v)
        return items, pos
    if major == 5:
        out = {}
        for _ in range(val):
            k, pos = cbor_decode(data, pos)
            v, pos = cbor_decode(data, pos)
            out[k] = v
        return out, pos
    raise ValueError(f"CBOR major 类型不支持: {major}")


def parse_rkp_info(leaf) -> dict:
    """RKP provisioning 扩展 (.30) 是 CBOR map：
    1=本批次签发数量, 3=厂商, 5={1: APPROVED/NOT_APPROVED, 2: 摘要, 6: PHONE/TABLET},
    7=日期 YYYYMMDD, 8=颜色。"""
    try:
        ext = leaf.extensions.get_extension_for_oid(RKP_INFO_OID)
    except Exception:  # noqa: BLE001
        return {}
    try:
        doc, _ = cbor_decode(ext.value.value)
    except Exception as exc:  # noqa: BLE001
        return {"_error": f"RKP 扩展解析失败: {exc}"}
    if not isinstance(doc, dict):
        return {}
    info = {}
    if isinstance(doc.get(3), str):
        info["manufacturer"] = doc[3]
    dev = doc.get(5)
    if isinstance(dev, dict):
        if isinstance(dev.get(1), str):
            info["state"] = dev[1]
        if isinstance(dev.get(6), str):
            info["device_type"] = dev[6]
        if isinstance(dev.get(2), str):
            info["digest"] = dev[2]
    if isinstance(doc.get(1), int):
        info["batch"] = doc[1]
    if isinstance(doc.get(7), int):
        info["date"] = doc[7]
    if isinstance(doc.get(8), str):
        info["color"] = doc[8]
    return info


# --------------------------------------------------------------------------- #
# 证书链校验
# --------------------------------------------------------------------------- #
def _der_exact(der: bytes) -> bytes:
    """按 DER 头里的长度截断，容忍有些源在末尾多贴了字符。"""
    if len(der) < 2 or der[0] != 0x30:
        return der
    ln = der[1]
    if ln < 0x80:
        total = 2 + ln
    else:
        n = ln & 0x7F
        total = 2 + n + int.from_bytes(der[2 : 2 + n], "big")
    return der[:total] if len(der) >= total else der


def _load_certs(b64s: list):
    certs = []
    for b in b64s:
        s = re.sub(r"\s+", "", b)
        body = s.rstrip("=")
        if len(body) % 4 == 1:  # 个别源的 base64 末尾多贴了一个字符
            body = body[:-1]
        der = base64.b64decode(body + "=" * (-len(body) % 4))
        certs.append(x509.load_der_x509_certificate(_der_exact(der)))
    return certs


def verify_chain(certs) -> tuple[bool, str]:
    """certs 为 leaf -> ... -> root。逐级验签 + 根自签 + 根属于已知官方根。"""
    if len(certs) < 2:
        return False, "证书链少于 2 张"
    for i in range(len(certs) - 1):
        try:
            certs[i].verify_directly_issued_by(certs[i + 1])
        except Exception as exc:  # noqa: BLE001
            return False, f"第 {i + 1} 张证书不是由第 {i + 2} 张签发 ({type(exc).__name__})"
    root = certs[-1]
    try:
        root.verify_directly_issued_by(root)
    except Exception:  # noqa: BLE001
        return False, "根证书不是自签名"
    subject = root.subject.rfc4514_string()
    if not any(h in subject for h in OFFICIAL_ROOT_HINTS):
        return False, f"根证书不是已知 Google 根: {subject}"
    return True, ""


# --------------------------------------------------------------------------- #
# 吊销列表
# --------------------------------------------------------------------------- #
def load_crl(args):
    """返回 (entries: dict[serial_upper_no_leading_zero -> status], meta: dict)"""
    raw = None
    src = ""
    if args.crl_file:
        p = Path(args.crl_file)
        if p.exists():
            raw = p.read_bytes()
            src = f"file://{p}"
    cache = Path(args.cache) / "status.json"
    if raw is None and args.crl_url == "cache":
        if cache.exists():
            raw = cache.read_bytes()
            src = "cache"
    if raw is None:
        try:
            raw = http_get(args.crl_url, timeout=args.crl_timeout)
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_bytes(raw)
            src = args.crl_url
        except Exception as exc:  # noqa: BLE001
            print(f"[warn] 拉取吊销列表失败: {exc}", file=sys.stderr)
            if cache.exists():
                raw = cache.read_bytes()
                src = "cache(stale)"
    if raw is None:
        return {}, {"source": None, "count": 0, "synced_at": None}
    try:
        doc = json.loads(raw)
        entries = {}
        for k, v in (doc.get("entries") or {}).items():
            status = (v or {}).get("status", "UNKNOWN") if isinstance(v, dict) else str(v)
            entries[k.strip().upper().lstrip("0") or "0"] = str(status).upper()
        return entries, {"source": src, "count": len(entries), "synced_at": iso(now_utc())}
    except Exception as exc:  # noqa: BLE001
        print(f"[warn] 解析吊销列表失败: {exc}", file=sys.stderr)
        return {}, {"source": None, "count": 0, "synced_at": None}


def crl_check(leaf_serial_hex: str, entries: dict) -> str:
    if not entries:
        return "unknown"
    key = leaf_serial_hex.upper().lstrip("0") or "0"
    st = entries.get(key)
    if not st:
        return "ok"
    if st in ("REVOKED", "SUSPENDED"):
        return "revoked"
    return st.lower()


# --------------------------------------------------------------------------- #
# 单份 keybox 分析
# --------------------------------------------------------------------------- #
def analyze_xml(xml_bytes: bytes, vendor_hint=None) -> dict:
    text = xml_bytes.decode("utf-8", "replace")
    res = {"ok": False}
    if "<AndroidAttestation" not in text or "<NumberOfKeyboxes" not in text:
        res["reason"] = "不是合法 AndroidAttestation XML"
        return res
    if not re.search(r"BEGIN (EC |RSA |)PRIVATE KEY", text):
        res["reason"] = "缺少私钥"
        return res
    did_m = re.search(r'DeviceID="([^"]*)"', text)
    res["device_id"] = did_m.group(1) if did_m else ""

    blocks = KEYBLOCK_RE.findall(text)
    if not blocks:
        res["reason"] = "没有 <Key> 块"
        return res
    algs = []
    chains = []
    for alg, body in blocks:
        algs.append(alg.lower())
        b64s = PEM_RE.findall(body)
        if b64s:
            chains.append((alg.lower(), b64s))
    if not chains:
        res["reason"] = "没有证书"
        return res
    res["algorithm"] = "+".join(sorted(set(algs)))

    primary_alg, primary_pems = chains[0]
    try:
        certs = _load_certs(primary_pems)
    except Exception as exc:  # noqa: BLE001
        res["reason"] = f"证书解析失败: {exc}"
        return res
    ok, why = verify_chain(certs)
    if not ok and verify_chain(list(reversed(certs)))[0]:
        certs = list(reversed(certs))
        ok, why = True, ""
    if not ok:
        res["reason"] = why
        return res

    leaf, root = certs[0], certs[-1]
    serial = format(leaf.serial_number, "X")
    nbf = leaf.not_valid_before_utc
    naf = leaf.not_valid_after_utc
    issuer = leaf.issuer.rfc4514_string()
    root_subject = root.subject.rfc4514_string()
    res.update({
        "serial": serial,
        "cert_count": len(certs),
        "chain_depth": len(certs),
        "leaf_not_before": iso(nbf),
        "leaf_not_after": iso(naf),
        "leaf_issuer": issuer,
        "root_subject": root_subject,
        "root_fp": root.fingerprint(hashes.SHA256()).hex(),
        "root_verified": True,
    })
    att = parse_attestation(leaf)
    rkp_info = parse_rkp_info(leaf)
    if rkp_info:
        res["rkp_info"] = rkp_info
    # RKP 判断：叶子由 Droid CAx 签发 / 带 RKP provisioning 扩展
    res["rkp"] = ("Droid CA" in issuer) or bool(rkp_info)
    res["attestation"] = att
    res["vendor"] = att.get("manufacturer") or rkp_info.get("manufacturer") or vendor_hint or None
    res["model"] = att.get("model") or rkp_info.get("device_type") or None
    res["boot_state"] = att.get("boot_state") or rkp_info.get("state")
    res["device_locked"] = att.get("device_locked")
    res["ok"] = True
    return res


def eval_candidate(c, now: datetime, entries: dict) -> dict:
    rec = dict(c)
    try:
        raw = http_get(c["url"], timeout=25)
        xml = decode_payload(raw, c["kind"])
    except Exception as exc:  # noqa: BLE001
        rec.update(ok=False, reason=f"下载/解码失败: {exc}")
        return rec
    sha = hashlib.sha256(xml).hexdigest()
    rec["sha256"] = sha
    rec["size"] = len(xml)
    if c.get("sha_hint") and sha != c["sha_hint"]:
        rec.update(ok=False, reason=f"SHA256 与源元数据不符 (got {sha[:12]} want {c['sha_hint'][:12]})")
        return rec
    info = analyze_xml(xml, c.get("vendor_hint"))
    rec.update(info)
    if not info.get("ok"):
        return rec
    # 有效期
    nbf = datetime.strptime(info["leaf_not_before"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    naf = datetime.strptime(info["leaf_not_after"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    rec["g3"] = (nbf <= now < naf)
    if not rec["g3"]:
        rec["reason"] = "已过期或尚未生效"
    rec["g1"] = bool(info.get("root_verified"))
    rev = crl_check(info["serial"], entries)
    rec["revocation"] = rev
    rec["g2"] = (rev == "ok")
    rec["three_green"] = bool(rec["g1"] and rec["g2"] and rec["g3"])
    rec["_xml"] = xml
    return rec


# --------------------------------------------------------------------------- #
# 组装
# --------------------------------------------------------------------------- #
def build(args) -> int:
    now = now_utc()
    errors = []
    entries, crl_meta = load_crl(args)

    gathers = []
    if "lonix" in args.sources:
        gathers.append(("lonix", gather_lonix))
    if "rawbin" in args.sources:
        gathers.append(("rawbin", gather_rawin))
    if "kp" in args.sources:
        gathers.append(("kp", gather_kp))
    if "yuri" in args.sources:
        gathers.append(("yuri", gather_yuri))

    cands = []
    for name, fn in gathers:
        got = fn(now, errors)
        print(f"[gather] {name}: {len(got)} 个候选")
        cands.extend(got)

    # 去重（同一 source+version）
    seen = set()
    uniq = []
    for c in cands:
        k = (c["source"], c["version"])
        if k in seen:
            continue
        seen.add(k)
        uniq.append(c)

    results = []
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        for rec in pool.map(lambda c: eval_candidate(c, now, entries), uniq):
            results.append(rec)

    # 按 sha256 合并同内容的不同来源
    by_sha = {}
    rejected = []
    for rec in results:
        if not rec.get("ok"):
            rejected.append({"source": rec["source"], "version": rec["version"], "reason": rec.get("reason") or "校验没通过"})
            print(f"[reject] {rec['source']}:{rec['version']}  {rec.get('reason') or '校验没通过'}")
            continue
        sha = rec["sha256"]
        item = by_sha.get(sha)
        if item is None:
            item = dict(rec)
            item["sources"] = [{"source": rec["source"], "version": rec["version"]}]
            item["_xml"] = rec["_xml"]
            by_sha[sha] = item
        else:
            item["sources"].append({"source": rec["source"], "version": rec["version"]})
            if not item.get("vendor") and rec.get("vendor"):
                item["vendor"] = rec.get("vendor")
        print(f"[ok] {rec['source']}:{rec['version']} -> {sha[:12]} serial={rec['serial']} vendor={rec.get('vendor')} "
              f"rkp={rec.get('rkp')} g1={rec['g1']} g2={rec['g2']} g3={rec['g3']} radio={rec.get('boot_state')}")

    # 叶子序列号相同 = 同一把 key（只是 XML 换行/来源不同），再按序列号合并一次
    by_serial = {}
    for sha in list(by_sha):
        it = by_sha[sha]
        first = by_serial.get(it["serial"])
        if first is None:
            by_serial[it["serial"]] = it
            continue
        for src in it["sources"]:
            if src not in first["sources"]:
                first["sources"].append(src)
        for k in ("vendor", "model", "boot_state", "rkp_info"):
            if not first.get(k) and it.get(k):
                first[k] = it.get(k)
        if it.get("rkp") and not first.get("rkp"):
            first["rkp"] = True
        print(f"[dup] {it['sha256'][:12]} 与 {first['sha256'][:12]} 序列号相同，合并到后者")
        by_sha.pop(sha)

    items = []
    out_dir = Path(args.out)
    keys_dir = out_dir / "keys"
    keys_dir.mkdir(parents=True, exist_ok=True)
    for sha, it in by_sha.items():
        kid = sha[:10]
        fname = f"{kid}.xml"
        (keys_dir / fname).write_bytes(it.pop("_xml"))
        it["id"] = kid
        it["key_file"] = f"keys/{fname}"
        it["name"] = f"{'RKP' if it.get('rkp') else 'LEGACY'}-{it.get('vendor') or 'unknown'}-{it['serial'][:8]}.xml"
        it["format"] = "rkp" if it.get("rkp") else "static"
        items.append(it)

    # 排序：三绿优先 -> RKP 优先 -> 到期晚的优先
    items.sort(key=lambda x: (x["three_green"], bool(x.get("rkp")), x["leaf_not_after"]), reverse=True)

    # 清理上次残留的 key 文件
    for old in keys_dir.glob("*.xml"):
        if old.stem not in {i["id"] for i in items}:
            old.unlink()

    counts = {
        "total": len(items),
        "rkp": sum(1 for i in items if i.get("rkp")),
        "static": sum(1 for i in items if not i.get("rkp")),
        "three_green": sum(1 for i in items if i["three_green"]),
        "revoked": sum(1 for i in items if i["revocation"] == "revoked"),
        "revocation_unknown": sum(1 for i in items if i["revocation"] == "unknown"),
        "rejected": len(rejected),
    }

    # latest：可用的里面选三绿 + 到期最晚
    good = [i for i in items if i["g3"] and i["revocation"] != "revoked"]
    good.sort(key=lambda x: (x["three_green"], bool(x.get("rkp")), x["leaf_not_after"]), reverse=True)

    def entry_of(b):
        url = b["key_file"]
        if args.base_url:
            url = args.base_url.rstrip("/") + "/" + url
        return {
            "id": b["id"],
            "version": b["id"],
            "name": b["name"],
            "url": url,
            "sha256": b["sha256"],
            "expires": b["leaf_not_after"].replace("T", " ").replace("Z", ""),
            "vendor": b.get("vendor"),
            "rkp": b.get("rkp"),
            "three_green": b["three_green"],
        }

    latest = entry_of(good[0]) if good else None
    green_entries = [entry_of(i) for i in good if i["three_green"]]

    # 每个厂商一份最佳（三绿里 RKP 优先、到期最晚），给手机按机型厂商优先选 key
    vendors = {}
    for e in green_entries:
        v = (e.get("vendor") or "").strip()
        if not v:
            continue
        slug = re.sub(r"[^a-z0-9]+", "", v.lower())
        if slug and slug not in vendors:
            vendors[slug] = e

    vendors_dir = out_dir / "vendors"
    vendors_dir.mkdir(parents=True, exist_ok=True)
    for old in vendors_dir.glob("*.json"):
        if old.stem not in vendors and old.stem != "index":
            old.unlink()
    for slug, e in vendors.items():
        (vendors_dir / f"{slug}.json").write_text(json.dumps(e, ensure_ascii=False, indent=2), encoding="utf-8")
    (vendors_dir / "index.json").write_text(
        json.dumps({"schema": "keypool-vendors/1", "generated_at": iso(now), "vendors": sorted(vendors.keys())}, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )

    # 所有三绿 key，一行一个 JSON（供不认识机型时随机挑）
    (out_dir / "green.jsonl").write_text(
        "".join(json.dumps(e, ensure_ascii=False, separators=(",", ":")) + "\n" for e in green_entries),
        encoding="utf-8",
    )

    # 精简状态表（给手机端对照：当前序列号是否被吊销 / 还是不是三绿）
    status_entries = {}
    for i in items:
        if i["revocation"] == "revoked":
            st = "REVOKED"
        elif i["revocation"] == "unknown":
            st = "UNKNOWN"
        else:
            st = "OK"
        status_entries[str(i["serial"]).upper()] = {
            "status": st,
            "three_green": bool(i["three_green"]),
            "expires": i["leaf_not_after"],
        }
    status_doc = {
        "schema": "keypool-status/1",
        "generated_at": iso(now),
        "crl": crl_meta,
        "entries": status_entries,
    }
    (out_dir / "status.json").write_text(json.dumps(status_doc, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    catalog = {
        "schema": "keypool/1",
        "generated_at": iso(now),
        "counts": counts,
        "crl": crl_meta,
        "latest": latest["id"] if latest else None,
        "vendors": {slug: e["id"] for slug, e in vendors.items()},
        "items": [{k: v for k, v in i.items() if not k.startswith("_")} for i in items],
    }
    (out_dir / "catalog.json").write_text(json.dumps(catalog, ensure_ascii=False, indent=2), encoding="utf-8")
    (out_dir / "latest.json").write_text(json.dumps(latest, ensure_ascii=False, indent=2), encoding="utf-8")
    (out_dir / "rejected.json").write_text(json.dumps({"generated_at": iso(now), "errors": errors, "rejected": rejected}, ensure_ascii=False, indent=2), encoding="utf-8")

    print(f"[done] 有效 {counts['total']}（RKP {counts['rkp']} / 静态 {counts['static']}），三绿 {counts['three_green']}，"
          f"已吊销 {counts['revoked']}，吊销未知 {counts['revocation_unknown']}，淘汰 {counts['rejected']}")
    if latest:
        print(f"[latest] {latest['name']} -> {latest['url']}  expires={latest['expires']}  three_green={latest['three_green']}")
    if vendors:
        print("[vendors] " + ", ".join(f"{s}={e['id']}" for s, e in vendors.items()))
    for e in errors:
        print(f"[warn] {e}", file=sys.stderr)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="自建 keybox 密钥池")
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="采集并生成密钥池")
    b.add_argument("--out", default="site", help="输出目录（默认 site）")
    b.add_argument("--cache", default=".cache", help="吊销列表缓存目录（默认 .cache）")
    b.add_argument("--base-url", default=os.environ.get("POOL_BASE_URL", ""), help="写进 latest.json 的 URL 前缀")
    b.add_argument("--crl-url", default=CRL_URL, help="吊销列表地址，或 'cache' 只用缓存")
    b.add_argument("--crl-file", default="", help="本地吊销列表 JSON 文件（优先于 --crl-url）")
    b.add_argument("--crl-timeout", type=int, default=20)
    b.add_argument("--jobs", type=int, default=8)
    b.add_argument("--sources", default="lonix,rawbin,kp,yuri", help="逗号分隔：lonix,rawbin,kp,yuri")
    args = ap.parse_args()
    args.sources = [s.strip() for s in args.sources.split(",") if s.strip()]
    if args.cmd == "build":
        if not args.base_url and os.environ.get("GITHUB_REPOSITORY") and os.environ.get("GITHUB_REF_NAME") == "main":
            args.base_url = f"https://raw.githubusercontent.com/{os.environ['GITHUB_REPOSITORY']}/main/{args.out.strip('./')}"
        return build(args)
    return 1


if __name__ == "__main__":
    sys.exit(main())
