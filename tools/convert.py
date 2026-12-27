import torch, numpy as np
import coremltools as ct
from encode import w, encode
import torch.nn.functional as F
from pathlib import Path

# Fixed 224 px input. Precompute the reference bicubic position interpolation.
p=w['pos_embed']
patch=F.interpolate(p[:,1:].reshape(1,37,37,384).permute(0,3,1,2),scale_factor=(16.1/37,16.1/37),mode='bicubic',align_corners=False)
pos=torch.cat([p[:,:1],patch.flatten(2).transpose(1,2)],1)
class Global(torch.nn.Module):
    def forward(self,x):
        def norm(y,k):return F.layer_norm(y,(384,),w[k+'.weight'],w[k+'.bias'],1e-6)
        def linear(y,k):return F.linear(y,w[k+'.weight'],w[k+'.bias'])
        x=F.conv2d(x,w['patch_embed.proj.weight'],w['patch_embed.proj.bias'],stride=14).flatten(2).transpose(1,2)
        x=torch.cat([w['cls_token'],x],1)+pos
        for i in range(12):
            k='blocks.%d.'%i
            q,key,v=linear(norm(x,k+'norm1'),k+'attn.qkv').reshape(1,257,3,6,64).permute(2,0,3,1,4).unbind(0)
            z=F.scaled_dot_product_attention(q,key,v).transpose(1,2).reshape(1,257,384)
            x=x+w[k+'ls1.gamma']*linear(z,k+'attn.proj')
            x=x+w[k+'ls2.gamma']*linear(F.gelu(linear(norm(x,k+'norm2'),k+'mlp.fc1')),k+'mlp.fc2')
        return norm(x[:,:1,:],'norm').reshape(384)
pix=torch.randint(0,256,(1,224,224,3),generator=torch.Generator().manual_seed(42))
x=((pix.float()/255-torch.tensor([.485,.456,.406]))/torch.tensor([.229,.224,.225])).permute(0,3,1,2).contiguous()
model=Global().eval()
ref=encode(pix)[0,0]
assert np.dot(ref,F.normalize(model(x),dim=0).numpy())>.99999
x.numpy().tofile('testinput')
ref.tofile('expected')
traced=torch.jit.trace(model,x)
m=ct.convert(traced,inputs=[ct.TensorType(name='pixels',shape=x.shape,dtype=np.float32)],outputs=[ct.TensorType(name='embedding',dtype=np.float32)],minimum_deployment_target=ct.target.macOS15,convert_to='mlprogram',skip_model_load=True)
m.save('DinoGlobal.mlpackage')
