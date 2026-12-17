extends RefCounted
## The server's own key and certificate for DTLS (server.cfg `encrypt`):
## made on first start and kept beside server.cfg as server.key and
## server.crt, read back on every later start. Players pin the certificate
## the first time they come in (RelayProtocol), so the same files must stay:
## a new key makes every returning player's game warn that the server
## changed. Nothing here is a secret of ours: each server makes its own.

const Proto = preload("relay_protocol.gd")

## {"key": CryptoKey, "cert": X509Certificate, "pem", "print", "made": bool}
## or {"error": "..."} when the files exist but cannot be read (never
## replaced then: the owner decides).
static func load_or_make(dir: String) -> Dictionary:
	var key_path := dir.path_join("server.key")
	var cert_path := dir.path_join("server.crt")
	if FileAccess.file_exists(key_path) or FileAccess.file_exists(cert_path):
		var key := CryptoKey.new()
		var cert := X509Certificate.new()
		if key.load(key_path) != OK or cert.load(cert_path) != OK:
			return {"error": "cannot read %s and %s: fix them, or delete both to make a new identity (players who were here before will be warned)" % [key_path, cert_path]}
		return _identity(key, cert, false, FileAccess.get_file_as_string(cert_path))
	var pair := _generate()
	if (pair[0] as CryptoKey).save(key_path) != OK or (pair[1] as X509Certificate).save(cert_path) != OK:
		return {"error": "cannot write %s and %s" % [key_path, cert_path]}
	# The PEM as the file has it (save_to_string leaves a NUL on the end).
	return _identity(pair[0], pair[1], true, FileAccess.get_file_as_string(cert_path))

## A fresh identity in memory (tests).
static func make() -> Dictionary:
	var pair := _generate()
	return _identity(pair[0], pair[1], true)

## [CryptoKey, X509Certificate]: RSA 2048 (about 20 ms) and a certificate
## for TLS_HOST good for fifty years.
static func _generate() -> Array:
	var crypto := Crypto.new()
	var key := crypto.generate_rsa(2048)
	return [key, crypto.generate_self_signed_certificate(key, "CN=%s,O=GEARSMITH,C=US" % Proto.TLS_HOST, "20240101000000", "20740101000000")]

static func _identity(key: CryptoKey, cert: X509Certificate, made: bool, pem := "") -> Dictionary:
	pem = _clean(pem if pem != "" else cert.save_to_string())
	return {"key": key, "cert": cert, "pem": pem, "print": Proto.fingerprint(pem), "made": made}

## One certificate's PEM, nothing after its END line.
static func _clean(pem: String) -> String:
	var end := pem.find("-----END CERTIFICATE-----")
	return pem.left(end + 25) + "\n" if end >= 0 else pem
