# Convert the OpenCV Zoo SFace model (Apache 2.0) to Core ML and check it against onnxruntime.
# Needs: coremltools onnx onnx2torch torch onnxruntime numpy. Run from a directory of your choice.
# Input: models/face_recognition_sface_2021dec.onnx; downloaded from
# https://huggingface.co/opencv/face_recognition_sface when it is not there. Either way its sha256
# must be the one pinned here (tools/far.py pins the same), or nothing is converted.
# Output: models/SFace.mlpackage plus check_x/check_y.npy.
import hashlib, pathlib, sys, urllib.request
p='models/face_recognition_sface_2021dec.onnx'
SHA256='0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79'
if not pathlib.Path(p).exists():
    pathlib.Path('models').mkdir(exist_ok=True)
    urllib.request.urlretrieve('https://huggingface.co/opencv/face_recognition_sface/resolve/main/face_recognition_sface_2021dec.onnx', p)
got=hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()
if got!=SHA256: sys.exit(f'convert-sface: {p} has sha256 {got}, not the pinned {SHA256}. Nothing converted.')
import numpy as np, onnx, torch, onnxruntime as ort, coremltools as ct
from onnx2torch import convert
m=onnx.load(p); print('inputs',[(i.name,[d.dim_value for d in i.type.tensor_type.shape.dim]) for i in m.graph.input][:2], 'ops',sorted({n.op_type for n in m.graph.node}))
t=convert(m).eval()
x=np.random.default_rng(0).uniform(0,255,(1,3,112,112)).astype(np.float32)
a=ort.InferenceSession(p).run(None,{m.graph.input[0].name:x})[0]
b=t(torch.from_numpy(x)).detach().numpy()
print('onnx vs torch max abs diff',np.abs(a-b).max(),'cos',float((a*b).sum()/np.linalg.norm(a)/np.linalg.norm(b)))
tr=torch.jit.trace(t,torch.from_numpy(x))
ml=ct.convert(tr,inputs=[ct.TensorType(name='image',shape=(1,3,112,112))],outputs=[ct.TensorType(name='embedding')],convert_to='mlprogram',minimum_deployment_target=ct.target.macOS13,compute_precision=ct.precision.FLOAT32)
ml.save('models/SFace.mlpackage'); np.save('models/check_x.npy',x); np.save('models/check_y.npy',a); print('saved')
