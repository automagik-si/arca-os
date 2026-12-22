# SPDX-License-Identifier: Apache-2.0
"""Validate the certificate inventory and UEFI variables used by the production CA."""

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
from pathlib import Path
import re
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import UUID

MS_2011_SHA256 = "48E99B991F57FC52F76149599BFF0A58C47154229B9F8D603AC40D3500248507"
MS_2023_SHA256 = "F6124E34125BEE3FE6D79A574EAA7B91C0E7BD9D929C1A321178EFD611DAD901"
CAS = ("root-E1", "secureboot-E1", "update-E1", "hotfix-E1", "support-E1")
PK = "secureboot-PK-R1"
KEKS = ("secureboot-KEK-R1", "secureboot-KEK-R2")
DB_KEYS = ("secureboot-DB-1-R1", "secureboot-DB-2-R1")
ARCA_CERTS = (*CAS, PK, *KEKS, *DB_KEYS)

GLOBAL_VARIABLE = UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c").bytes_le
IMAGE_DATABASE = UUID("d719b2cb-3d3a-4596-a3bc-dad00e67656f").bytes_le
PKCS7 = UUID("4aafd29d-68df-49ee-8aa9-347d375665a7").bytes_le
X509 = UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072").bytes_le
ESL_HEADER = struct.Struct("<16sIII")
AUTH_HEADER = struct.Struct("<16sIHH16s")
SIGNED_DATA_OID = bytes.fromhex("06092a864886f70d010702")
ENCRYPTED_KEY = re.compile(rb"^(-----BEGIN ENCRYPTED|Proc-Type:.*ENCRYPTED)", flags=re.MULTILINE)
PEM_CERTIFICATE = re.compile(rb"\s*-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----\s*")


def openssl(*args):
    result = subprocess.run(["openssl", *args], capture_output=True, check=True)
    return result.stdout


def certificate_der(path):
    if not PEM_CERTIFICATE.fullmatch(path.read_bytes()):
        raise ValueError(f"{path.name} must contain one X.509 PEM certificate")
    return openssl("x509", "-in", path, "-outform", "DER")


def sha256(der):
    return hashlib.sha256(der).hexdigest().upper()


def certificate_inventory(files):
    db_names = [*DB_KEYS, "ms-uefi-2011"]
    if (files / "ms-uefi-2023.crt").exists():
        db_names.append("ms-uefi-2023")
    extras = sorted(files.glob("extra-db-*.crt"))
    if any(not re.fullmatch(r"extra-db-[1-9][0-9]*", path.stem) for path in extras):
        raise ValueError("invalid extra DB certificate filename")
    db_names.extend(path.stem for path in extras)
    arca_and_vendor_names = (*ARCA_CERTS, *db_names[len(DB_KEYS):])
    certs = {name: certificate_der(files / f"{name}.crt") for name in arca_and_vendor_names}
    if sha256(certs["ms-uefi-2011"]) != MS_2011_SHA256:
        raise ValueError("Microsoft UEFI CA 2011 fingerprint mismatch")
    if "ms-uefi-2023" in certs and sha256(certs["ms-uefi-2023"]) != MS_2023_SHA256:
        raise ValueError("Microsoft UEFI CA 2023 fingerprint mismatch")
    return certs, db_names


def inventory_metadata(files, certs, db_names):
    pins = dict(zip(("root_ca", "update_ca", "secureboot_pk", "secureboot_db1", "secureboot_db2"),
                    (CAS[0], CAS[2], PK, *DB_KEYS), strict=True))
    pins.update((name.replace("-", "_"), name) for name in db_names[len(DB_KEYS):])
    fingerprints = "".join(f"{label}_sha256={sha256(certs[name])}\n" for label, name in pins.items())
    skis = []
    for name in ARCA_CERTS:
        output = openssl("x509", "-in", files / f"{name}.crt", "-noout", "-ext", "subjectKeyIdentifier")
        match = re.search(rb"^\s*((?:[A-Fa-f0-9]{2}:){19}[A-Fa-f0-9]{2})\s*$", output, flags=re.MULTILINE)
        if match is None:
            raise ValueError(f"{name} has no valid subject key identifier")
        skis.append(match[1].replace(b":", b"").decode().lower())
    return fingerprints.encode(), ("\n".join(skis) + "\n").encode()


def signature_entries(data):
    while data:
        if len(data) < ESL_HEADER.size:
            raise ValueError("truncated EFI signature list")
        kind, size, header, entry_size = ESL_HEADER.unpack_from(data)
        start = ESL_HEADER.size + header
        if size > len(data) or size <= start or entry_size <= 16 or (size - start) % entry_size:
            raise ValueError("invalid EFI signature list size")
        for offset in range(start, size, entry_size):
            yield kind, data[offset + 16:offset + entry_size]
        data = data[size:]


def der_value(data, offset):
    """Return the bounds of a DER SEQUENCE value."""
    if offset + 2 > len(data) or data[offset] != 0x30:
        raise ValueError("expected DER sequence")
    length = data[offset + 1]
    start = offset + 2
    if length & 0x80:
        count = length & 0x7f
        if not 0 < count <= len(data) - start:
            raise ValueError("invalid DER length")
        length = int.from_bytes(data[start:start + count], "big")
        start += count
    if start + length > len(data):
        raise ValueError("truncated DER value")
    return start, start + length


def der_encode(tag, data):
    length = len(data)
    if length < 0x80:
        return bytes((tag, length)) + data
    encoded = length.to_bytes((length.bit_length() + 7) // 8, "big")
    return bytes((tag, 0x80 | len(encoded))) + encoded + data


def verify_dbx(esl, bundle, certs, db_names):
    if not esl:
        return
    for _ in signature_entries(esl):
        pass
    protected_certs = {name: certs[name] for name in (*db_names, "root-E1", "secureboot-E1")}
    rotation = bundle / "certs/efi/updates/secureboot-DB-3-R1.crt"
    if rotation.exists():
        protected_certs[rotation.stem] = certificate_der(rotation)
    for name, der in protected_certs.items():
        tbs_start, _ = der_value(der, 0)
        _, tbs_end = der_value(der, tbs_start)
        tbs = der[tbs_start:tbs_end]
        protected = (der, *(digest(data).digest() for data in (der, tbs)
                            for digest in (hashlib.sha256, hashlib.sha384, hashlib.sha512)))
        if any(value in esl for value in protected):
            raise ValueError(f"DBX would revoke {name}")


def verify_allowlist(esl, certs, names, variable):
    expected = sorted((X509, certs[name]) for name in names)
    if sorted(signature_entries(esl)) != expected:
        raise ValueError(f"{variable} certificate entries do not match the expected inventory")


def split_auth(data):
    if len(data) < AUTH_HEADER.size:
        raise ValueError("truncated EFI authentication descriptor")
    stamp, cert_size, revision, kind, guid = AUTH_HEADER.unpack_from(data)
    end = 16 + cert_size
    if not AUTH_HEADER.size < end <= len(data) or (revision, kind, guid) != (0x0200, 0x0EF1, PKCS7):
        raise ValueError("invalid EFI authentication descriptor")
    return stamp, data[AUTH_HEADER.size:end], data[end:]


def verify_auth(files, variable, signer, work):
    auth = files / f"{variable.upper()}.auth"
    stamp, signature, esl = split_auth(auth.read_bytes())
    start, end = der_value(signature, 0)
    if end != len(signature) or start == end:
        raise ValueError(f"{auth.name} contains an invalid PKCS#7 signature")
    # EFI accepts bare SignedData, while OpenSSL expects it in a ContentInfo envelope.
    if signature[start] == 0x02:
        signature = der_encode(0x30, SIGNED_DATA_OID + der_encode(0xA0, signature))
    guid = GLOBAL_VARIABLE if variable in ("PK", "KEK") else IMAGE_DATABASE
    content = variable.encode("utf-16le") + guid + struct.pack("<I", 0x27) + stamp + esl
    (work / "signature").write_bytes(signature)
    (work / "content").write_bytes(content)
    try:
        openssl("smime", "-verify", "-binary", "-inform", "DER", "-nointern", "-noverify",
                "-certfile", signer, "-in", work / "signature", "-content", work / "content")
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{auth.name} has an invalid signature for {signer.name}") from error
    return esl


def dbx_metadata(esl):
    return b"" if esl else b"dbx_mode=empty_opt_in\n"


def warn_before_end(files):
    """Warn from two years before the first certificate ends. Arca OS 2 never checks the date, so it stops no build."""
    ends = [openssl("x509", "-in", files / f"{name}.crt", "-noout", "-enddate", "-dateopt", "iso_8601").decode()
            for name in ARCA_CERTS]
    end = min(datetime.fromisoformat(line.strip().removeprefix("notAfter=")) for line in ends)
    now = datetime.now(timezone.utc)
    if end - now > timedelta(days=731):
        return
    stars = "*" * 78
    print(f"""{stars}
WARNING: the certificates of the production CA {"end" if end > now else "ended"} on {end:%Y-%m-%d}.
The build goes on. Machines with Arca OS 2 do not check this date, so they still
start and take updates. Do not give them a new CA because of it: they would refuse
the next update. See "The end date" in doc/reference/arca-secure-boot.md.
{stars}""", file=sys.stderr)


def check_bundle(bundle, certs, db_names, fingerprints, skis, expected_pin):
    files = bundle / "files"
    if skis != (files / "production-cert-subject-key-ids.txt").read_bytes():
        raise ValueError("production subject key IDs do not match the certificate inventory")

    expected_files = {"production-cert-subject-key-ids.txt", "PK.auth", "KEK.auth", "DB.auth", "DBX.auth"}
    expected_files.update(f"{name}.crt" for name in certs)
    expected_files.update(f"{name}.der" for name in (PK, *KEKS, *DB_KEYS))
    if {path.name for path in files.iterdir()} != expected_files:
        raise ValueError("unexpected or missing files in the production certificate inventory")
    for name in (PK, *KEKS, *DB_KEYS):
        if (files / f"{name}.der").read_bytes() != certs[name]:
            raise ValueError(f"{name}.der does not match its PEM certificate")

    root = files / "root-E1.crt"
    secureboot = files / "secureboot-E1.crt"
    openssl("verify", "-no_check_time", "-trusted", root, *(files / f"{name}.crt" for name in CAS))
    openssl("verify", "-no_check_time", "-trusted", root, "-untrusted", secureboot, "-purpose", "sslserver",
            *(files / f"{name}.crt" for name in (PK, *KEKS, *DB_KEYS)))

    key = bundle / "certs" / f"{DB_KEYS[0]}.key"
    if ENCRYPTED_KEY.search(key.read_bytes()):
        raise ValueError(f"certs/{key.name} has a passphrase, and a build cannot type one. "
                         "Store it without a passphrase: see doc/reference/arca-secure-boot.md")
    if openssl("pkey", "-in", key, "-passin", "pass:", "-pubout") != openssl(
            "x509", "-in", files / f"{DB_KEYS[0]}.crt", "-pubkey", "-noout"):
        raise ValueError("Secure Boot DB-1 private key does not match its certificate")

    with TemporaryDirectory() as scratch:
        work = Path(scratch)
        pk = files / f"{PK}.crt"
        kek = files / f"{KEKS[0]}.crt"
        for variable, signer, names in (("PK", pk, (PK,)), ("KEK", pk, KEKS), ("db", kek, db_names)):
            esl = verify_auth(files, variable, signer, work)
            verify_allowlist(esl, certs, names, variable)
        esl = verify_auth(files, "dbx", kek, work)
        verify_dbx(esl, bundle, certs, db_names)
    stored = (bundle / "FINGERPRINTS").read_bytes()
    if not esl and b"dbx_mode=empty_opt_in" not in stored.splitlines():
        raise ValueError("empty DBX requires an explicit opt-in in FINGERPRINTS")
    fingerprints += dbx_metadata(esl)
    if fingerprints != stored:
        raise ValueError("FINGERPRINTS does not match the production certificate inventory and DBX mode")
    if expected_pin is not None and fingerprints != expected_pin.read_bytes():
        raise ValueError("trusted FINGERPRINTS does not match the production CA and DBX mode")
    warn_before_end(files)


def prepare_bundle(bundle, certs, db_names, fingerprints, skis, source, allow_empty_dbx):
    files = bundle / "files"
    db = bundle / "DB.esl"
    verify_allowlist(db.read_bytes(), certs, db_names, "db")
    revocations = b""
    if source is not None:
        revocations = source.read_bytes()
        if revocations[24:40] == PKCS7:
            _, _, revocations = split_auth(revocations)
        if not revocations:
            raise ValueError("the supplied DBX contains no EFI signature lists")
    elif not allow_empty_dbx:
        raise ValueError("DBX is required unless empty DBX was explicitly allowed")
    verify_dbx(revocations, bundle, certs, db_names)
    (bundle / "DBX.esl").write_bytes(revocations)
    (bundle / "FINGERPRINTS").write_bytes(fingerprints + dbx_metadata(revocations))
    (files / "production-cert-subject-key-ids.txt").write_bytes(skis)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "check"))
    parser.add_argument("bundle", type=Path)
    dbx = parser.add_mutually_exclusive_group()
    dbx.add_argument("--dbx", type=Path)
    dbx.add_argument("--allow-empty-dbx", action="store_true")
    parser.add_argument("--expect-fingerprints", type=Path)
    args = parser.parse_args()
    files = args.bundle / "files"
    try:
        certs, db_names = certificate_inventory(files)
        fingerprints, skis = inventory_metadata(files, certs, db_names)
        if args.action == "prepare":
            prepare_bundle(args.bundle, certs, db_names, fingerprints, skis, args.dbx, args.allow_empty_dbx)
        else:
            check_bundle(args.bundle, certs, db_names, fingerprints, skis, args.expect_fingerprints)
    except subprocess.CalledProcessError as error:
        print(f"production CA: {error.cmd[1]} failed: {error.stderr.decode().strip()}", file=sys.stderr)
        return 1
    except (OSError, ValueError) as error:
        print(f"production CA: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
