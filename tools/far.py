# /// script
# requires-python = ">=3.10"
# dependencies = ["opencv-python-headless>=4.9", "numpy"]
# ///
"""False accept rate of SFace at Glance's threshold, counted the way Microsoft asks for
Windows Hello face (FAR < 0.001%, checked over unique comparisons between unique samples:
https://learn.microsoft.com/windows-hardware/design/device-experiences/windows-hello-biometric-requirements).

Run:    uv run tools/far.py <dir>
Input:  <dir> holds lfw.tgz (Labeled Faces in the Wild, https://ndownloader.figshare.com/files/5976018),
        face_recognition_sface_2021dec.onnx and face_detection_yunet_2023mar.onnx (OpenCV Zoo).
Output: the impostor and genuine score counts per threshold on stdout. Embeddings are cached in
        <dir>/lfw-sface.npz. Nothing is written to the repo.

What it does not show: these are visible-light photos aligned with YuNet, Glance matches infrared
frames aligned with Vision landmarks. Microsoft calls that a bias error. It bounds the model, not
the camera.
"""
import sys, tarfile, pathlib
import numpy as np, cv2

THRESHOLD = 0.60          # Tuning.matchThreshold
TARGET_FAR = 1e-5         # 0.001 %
SHA = {"face_recognition_sface_2021dec.onnx": "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"}


def embed_all(d: pathlib.Path):
    cache = d / "lfw-sface.npz"
    if cache.exists():
        z = np.load(cache, allow_pickle=False)
        return z["names"], z["emb"]
    import hashlib
    for f, want in SHA.items():
        assert hashlib.sha256((d / f).read_bytes()).hexdigest() == want, f"{f}: not the pinned model"
    det = cv2.FaceDetectorYN.create(str(d / "face_detection_yunet_2023mar.onnx"), "", (250, 250), 0.5)
    rec = cv2.FaceRecognizerSF.create(str(d / "face_recognition_sface_2021dec.onnx"), "")
    names, emb, skipped = [], [], 0
    with tarfile.open(d / "lfw.tgz") as tar:
        for m in tar:
            if not m.name.endswith(".jpg"):
                continue
            img = cv2.imdecode(np.frombuffer(tar.extractfile(m).read(), np.uint8), cv2.IMREAD_COLOR)
            det.setInputSize((img.shape[1], img.shape[0]))
            _, faces = det.detect(img)
            if faces is None:
                skipped += 1
                continue
            # LFW centres its subject: take the face nearest the middle, not a bystander.
            c = np.array([img.shape[1] / 2, img.shape[0] / 2])
            face = min(faces, key=lambda f: np.linalg.norm(f[:2] + f[2:4] / 2 - c))
            e = rec.feature(rec.alignCrop(img, face)).ravel()
            names.append(pathlib.Path(m.name).parent.name)
            emb.append(e / np.linalg.norm(e))
    print(f"embedded {len(emb)} images, no face found in {skipped}", file=sys.stderr)
    names, emb = np.array(names), np.array(emb, np.float32)
    np.savez(cache, names=names, emb=emb)
    return names, emb


def report(title, impostor, genuine):
    c = impostor.size
    hits = int((impostor >= THRESHOLD).sum())
    print(f"\n{title}")
    print(f"  impostor comparisons {c:,}; Microsoft asks for 2,500,000 at 96 % confidence")
    print(f"  highest impostor score {impostor.max():.3f}")
    for t in (0.363, 0.50, THRESHOLD, 0.70):
        k = int((impostor >= t).sum())
        tar = float((genuine >= t).mean()) if genuine.size else float("nan")
        print(f"  threshold {t:.3f}: {k:,} false accepts, FAR {k / c:.2e}; genuine pairs accepted {tar:.1%} of {genuine.size:,}")
    if hits == 0:
        print(f"  at {THRESHOLD}: 0 false accepts, so FAR < {TARGET_FAR:.0e} holds with confidence {1 - 1 / (c * TARGET_FAR):.1%} (Microsoft's formula)")
    else:
        print(f"  at {THRESHOLD}: measured FAR {hits / c:.2e}, target {TARGET_FAR:.0e}: {'pass' if hits / c < TARGET_FAR else 'FAIL'}")
    s = np.sort(impostor)[::-1]
    k = int(c * TARGET_FAR)
    print(f"  lowest threshold with FAR < {TARGET_FAR:.0e} on this set: {s[k]:.3f}")


def main():
    d = pathlib.Path(sys.argv[1])
    names, emb = embed_all(d)
    people, first, inverse = np.unique(names, return_index=True, return_inverse=True)

    # Genuine: every pair of two different photos of one person.
    sim = emb @ emb.T
    iu = np.triu_indices(len(emb), 1)
    same = inverse[iu[0]] == inverse[iu[1]]
    genuine = sim[iu][same]

    # Unique samples, as Microsoft counts: one photo per person, every pair once.
    one = emb[first]
    s1 = one @ one.T
    report(f"One photo per person ({len(people):,} people)", s1[np.triu_indices(len(one), 1)], genuine)
    # Every photo against every photo of another person. More comparisons, not independent ones.
    report(f"Every photo ({len(emb):,} photos)", sim[iu][~same], genuine)


def selfcheck():
    a = np.array([[1, 0], [0, 1], [1, 0]], np.float32)
    s = a @ a.T
    assert s[0, 2] == 1 and s[0, 1] == 0
    assert abs((1 - 1 / (2_500_000 * TARGET_FAR)) - 0.96) < 1e-9   # Microsoft's worked example


if __name__ == "__main__":
    selfcheck()
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main()
