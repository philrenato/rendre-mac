# Writes fixtures/three_blocks.glb: three 0.4 boxes (Block A, B, C) with flat materials, a small synthetic scene for the tracks gates.
# usage: python3 -I scripts/make_three_blocks.py fixtures/three_blocks.glb
import json,struct,sys
def box(cx,cy,cz,s):
    h=s/2
    V=[];N=[];I=[]
    faces=[((0,0,1),[(-h,-h,h),(h,-h,h),(h,h,h),(-h,h,h)]),((0,0,-1),[(h,-h,-h),(-h,-h,-h),(-h,h,-h),(h,h,-h)]),
           ((1,0,0),[(h,-h,h),(h,-h,-h),(h,h,-h),(h,h,h)]),((-1,0,0),[(-h,-h,-h),(-h,-h,h),(-h,h,h),(-h,h,-h)]),
           ((0,1,0),[(-h,h,h),(h,h,h),(h,h,-h),(-h,h,-h)]),((0,-1,0),[(-h,-h,-h),(h,-h,-h),(h,-h,h),(-h,-h,h)])]
    for n,q in faces:
        b=len(V)
        for p in q: V.append((p[0]+cx,p[1]+cy,p[2]+cz)); N.append(n)
        I+= [b,b+1,b+2,b,b+2,b+3]
    return V,N,I
parts=[("Block A",(0,0.2,0),0.4,[0.8,0.2,0.2]),("Block B",(0.6,0.2,0),0.4,[0.2,0.6,0.8]),("Block C",(-0.6,0.2,0),0.4,[0.9,0.9,0.3])]
buf=bytearray(); views=[]; acc=[]; meshes=[]; nodes=[]; mats=[]
for i,(name,c,s,col) in enumerate(parts):
    V,N,I=box(*c,s)
    def add(data,target):
        while len(buf)%4: buf.append(0)
        off=len(buf); buf.extend(data); views.append({"buffer":0,"byteOffset":off,"byteLength":len(data),"target":target}); return len(views)-1
    vp=add(b"".join(struct.pack("<3f",*v) for v in V),34962)
    vn=add(b"".join(struct.pack("<3f",*n) for n in N),34962)
    vi=add(b"".join(struct.pack("<H",x) for x in I),34963)
    mn=[min(v[k] for v in V) for k in range(3)]; mx=[max(v[k] for v in V) for k in range(3)]
    acc.append({"bufferView":vp,"componentType":5126,"count":len(V),"type":"VEC3","min":mn,"max":mx})
    acc.append({"bufferView":vn,"componentType":5126,"count":len(N),"type":"VEC3"})
    acc.append({"bufferView":vi,"componentType":5123,"count":len(I),"type":"SCALAR"})
    a=len(acc)-3
    mats.append({"name":name+" mat","pbrMetallicRoughness":{"baseColorFactor":col+[1],"metallicFactor":0.0,"roughnessFactor":0.5}})
    meshes.append({"name":name,"primitives":[{"attributes":{"POSITION":a,"NORMAL":a+1},"indices":a+2,"material":i}]})
    nodes.append({"name":name,"mesh":i})
g={"asset":{"version":"2.0","generator":"synthetic fixture"},"scene":0,"scenes":[{"nodes":list(range(len(nodes)))}],"nodes":nodes,"meshes":meshes,"materials":mats,
   "accessors":acc,"bufferViews":views,"buffers":[{"byteLength":len(buf)}]}
js=json.dumps(g,separators=(",",":")).encode()
while len(js)%4: js+=b" "
while len(buf)%4: buf.append(0)
out=struct.pack("<III",0x46546C67,2,12+8+len(js)+8+len(buf))+struct.pack("<II",len(js),0x4E4F534A)+js+struct.pack("<II",len(buf),0x004E4942)+bytes(buf)
open(sys.argv[1],"wb").write(out); print(len(out))
