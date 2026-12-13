"""One exact, current IP subjectAltName and only one certificate; no network."""
import hashlib
import ipaddress
import re
import subprocess

def check_leaf(path, expected):
    if path.read_bytes().count(b"-----BEGIN CERTIFICATE-----") != 1:
        raise ValueError("only the pinned leaf is allowed")
    openssl = "/usr/bin/openssl"
    x509 = (openssl, "x509", "-in", str(path))
    no_output = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=True)
    subprocess.run(x509 + ("-noout", "-checkend", "0"), **no_output)
    subprocess.run((openssl, "verify", "-CAfile", str(path), "-check_ss_sig",
                    "-purpose", "sslserver", str(path)), **no_output)
    text = subprocess.run(x509 + ("-noout", "-text"), capture_output=True, text=True,
                          timeout=5, check=True).stdout
    lines = text.splitlines()
    index = [i for i, line in enumerate(lines[:-1]) if line.strip() == "X509v3 Subject Alternative Name:"]
    if len(index) != 1:
        raise ValueError("missing unique SAN")
    candidate = lines[index[0]+1].strip()
    match = re.fullmatch(r"IP Address:([0-9.]+)", candidate)
    if not match or ipaddress.IPv4Address(match[1]) != ipaddress.IPv4Address(expected):
        raise ValueError("unexpected IP SAN")
    cert = subprocess.run(x509 + ("-outform", "DER"), capture_output=True, timeout=5, check=True).stdout
    return hashlib.sha256(cert).hexdigest()
