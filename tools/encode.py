import torch, numpy as np
import torch.nn.functional as F
from pathlib import Path
torch.set_num_threads(3)
w=torch.load("small.pth",map_location="cpu",weights_only=True)
def norm(x,k):return F.layer_norm(x,(384,),w[k+'.weight'],w[k+'.bias'],1e-6)
def linear(x,k):return F.linear(x,w[k+'.weight'],w[k+'.bias'])
@torch.inference_mode()
def encode(x):
    x=x.float()/255
    x=((x-torch.tensor([.485,.456,.406]))/torch.tensor([.229,.224,.225])).permute(0,3,1,2)
    x=F.conv2d(x,w['patch_embed.proj.weight'],w['patch_embed.proj.bias'],stride=14).flatten(2).transpose(1,2)
    pos=w['pos_embed']
    patch=pos[:,1:].reshape(1,37,37,384).permute(0,3,1,2)
    patch=F.interpolate(patch,scale_factor=(16.1/37,16.1/37),mode='bicubic',align_corners=False)
    x=torch.cat([w['cls_token'].expand(len(x),-1,-1),x],1)+torch.cat([pos[:,:1],patch.flatten(2).transpose(1,2)],1)
    for i in range(12):
        k='blocks.%d.'%i
        q,k1,v=linear(norm(x,k+'norm1'),k+'attn.qkv').reshape(len(x),257,3,6,64).permute(2,0,3,1,4)
        z=F.scaled_dot_product_attention(q,k1,v).transpose(1,2).reshape(len(x),257,384)
        x=x+w[k+'ls1.gamma']*linear(z,k+'attn.proj')
        x=x+w[k+'ls2.gamma']*linear(F.gelu(linear(norm(x,k+'norm2'),k+'mlp.fc1')),k+'mlp.fc2')
    x=norm(x,'norm')
    grid=F.normalize(x[:,1:],dim=-1).reshape(-1,4,4,4,4,384).mean((2,4))
    return torch.cat([F.normalize(x[:,0],dim=-1)[:,None],grid.flatten(1,2)],1).numpy()
if __name__=='__main__':
    Path('features').mkdir(exist_ok=True)
    paths=[p for p in Path('inputs').iterdir() if not Path('features',p.name+'.npy').exists()]
    for i in range(0,len(paths),6):
        ps=paths[i:i+6]
        x=torch.from_numpy(np.stack([np.fromfile(p,np.uint8).reshape(224,224,4)[:,:,:3] for p in ps]))
        for p,y in zip(ps,encode(x)):
            assert np.isfinite(y).all()
            np.save('features/'+p.name,y)
    print(len(paths))
