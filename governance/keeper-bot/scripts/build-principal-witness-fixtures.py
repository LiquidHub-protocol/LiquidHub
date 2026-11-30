import json,rlp,copy
from pathlib import Path
from eth_hash.auto import keccak
from eth_abi import encode
from trie import HexaryTrie
out=Path(__file__).resolve().parent.parent/'test/fixtures'
out.mkdir(parents=True,exist_ok=True)
a=lambda n:n.to_bytes(20,'big')
h=lambda b:'0x'+b.hex()
V,M,N,D,T0,T1,W,OTHER=[a(n) for n in range(0x1001,0x1009)]
VC=keccak(b'native vault runtime');MC=keccak(b'native manager runtime')
def topic(sig):return keccak(sig.encode())
def addr(x):return b'\x00'*12+x
def log(emitter,sig,topics,data):return [emitter,[topic(sig)]+topics,data]
def transfer(fr,to,amount,token=T0):return log(token,'Transfer(address,address,uint256)',[addr(fr),addr(to)],encode(['uint256'],[amount]))
def normal_logs():return [log(N,'DecreaseLiquidity(uint256,uint128,uint256,uint256)',[(99).to_bytes(32,'big')],encode(['uint128','uint256','uint256'],[100,1000,0])),transfer(D,M,1000),log(N,'Collect(uint256,address,uint256,uint256)',[(99).to_bytes(32,'big')],encode(['address','uint256','uint256'],[h(M),1000,0])),transfer(M,V,1000),transfer(V,W,1000),log(V,'Withdraw(address,uint256,uint256,uint256)',[addr(W)],encode(['uint256','uint256','uint256'],[1000,0,1]))]
def receipt(logs,status=1,typ=2):
 r=rlp.encode([status,500000,b'\x00'*256,logs]);return bytes([typ])+r if typ else r

def header(parent,state,receipts,number):return rlp.encode([parent,b'\x00'*32,a(0),state,b'\x00'*32,receipts,b'\x00'*256,0,number,30000000,1000000,1700000000+number,b'',b'\x00'*32,b'\x00'*8])

def build(name,change=None,shares=0,status=1,typ=2,prefix=None,index=None,prefix_type=2):
 logs=normal_logs()
 if change:change(logs)
 vault_storage=HexaryTrie({});vault_storage[keccak((909).to_bytes(32,'big'))]=rlp.encode(7)
 share_slot=keccak(encode(['address','uint256'],[h(W),3]))
 if shares:vault_storage[keccak(share_slot)]=rlp.encode(shares)
 manager_storage=HexaryTrie({});position_slot=keccak(encode(['uint256','uint256'],[0,16]));manager_storage[keccak(position_slot)]=rlp.encode(99)
 accounts=HexaryTrie({});accounts[keccak(V)]=rlp.encode([1,0,vault_storage.root_hash,VC]);accounts[keccak(M)]=rlp.encode([1,0,manager_storage.root_hash,MC])
 parent=header(b'\x00'*32,accounts.root_hash,keccak(rlp.encode(b'')),99)
 txs=[receipt(x,typ=prefix_type) for x in prefix or []]+[receipt(logs,status,typ)];rt=HexaryTrie({})
 for i,r in enumerate(txs):rt[rlp.encode(i)]=r
 chosen=len(txs)-1 if index is None else index
 hd=header(keccak(parent),accounts.root_hash,rt.root_hash,100)
 proof=lambda trie,key:[h(rlp.encode(n)) for n in trie.get_proof(key)]
 return dict(name=name,header=h(hd),parentHeader=h(parent),receipt=h(txs[-1]),transactionIndex=chosen,tokenIndex=0,receiptProof=proof(rt,rlp.encode(len(txs)-1)),vaultAccountProof=proof(accounts,keccak(V)),sharesProof=proof(vault_storage,keccak(share_slot)),managerAccountProof=proof(accounts,keccak(M)),positionProof=proof(manager_storage,keccak(position_slot)),precedingReceipts=[h(x) for x in txs[:-1]],precedingProofs=[proof(rt,rlp.encode(i)) for i in range(len(txs)-1)])
valid=[build('Nitro internal receipt prefix',prefix=[[]],prefix_type=0x6a),build('strict principal pass through'),build('legacy receipt',typ=0),build('earlier unrelated receipt',prefix=[[]]),build('earlier other wallet deposit',prefix=[[log(V,'Deposit(address,uint256,uint256,uint256)',[addr(OTHER)],encode(['uint256']*3,[500,0,500]))]])]
invalid=[]
def bad(name,fn=None,**kw):invalid.append(build(name,fn,**kw))
bad('parent held legitimate shares',shares=1)
bad('failed transaction',status=0)
bad('unsupported receipt type',typ=0x7f)
bad('no LP decrease',lambda x:x.pop(0))
bad('zero LP principal',lambda x:x[0].__setitem__(2,encode(['uint128','uint256','uint256'],[100,0,0])))
bad('wrong NFT',lambda x:x[0][1].__setitem__(1,(98).to_bytes(32,'big')))
bad('wrong position manager emitter',lambda x:x[0].__setitem__(0,OTHER))
bad('forged Vault event',lambda x:x[-1].__setitem__(0,OTHER))
bad('zero burned shares',lambda x:x[-1].__setitem__(2,encode(['uint256']*3,[1000,0,0])))
bad('wrong beneficiary',lambda x:x[-1][1].__setitem__(1,addr(OTHER)))
bad('fake token transfer emitter',lambda x:x[1].__setitem__(0,OTHER))
bad('partial ambiguous principal',lambda x:x[-1].__setitem__(2,encode(['uint256']*3,[500,0,1])))
bad('owed fees mixed with principal',lambda x:x[2].__setitem__(2,encode(['address','uint256','uint256'],[h(M),1100,0])))
bad('collection routed elsewhere',lambda x:x[2].__setitem__(2,encode(['address','uint256','uint256'],[h(OTHER),1000,0])))
bad('DN repayment diversion',lambda x:x.insert(3,transfer(M,OTHER,1)))
bad('multiple withdrawals',lambda x:x.append(copy.deepcopy(x[-1])))
bad('LP reinvestment',lambda x:x.insert(4,log(N,'IncreaseLiquidity(uint256,uint128,uint256,uint256)',[(99).to_bytes(32,'big')],encode(['uint128','uint256','uint256'],[1,1,0]))))
for name,sig in [('refund','DepositRefunded(address,uint256,uint256)'),('bounty','KeeperBountyPaid(address,uint256)'),('rebate','Claimed(address,uint256,uint256)'),('company commission','AdminWithdrawal(uint256,address)'),('emergency exit','EmergencyWithdraw(address,uint256,uint256,uint256)')]:
 bad(name+' cannot prove principal drain',lambda x,sig=sig:x[-1][1].__setitem__(0,topic(sig)))
dep=log(V,'Deposit(address,uint256,uint256,uint256)',[addr(W)],encode(['uint256']*3,[1000,0,1]))
bad('same transaction legitimate mint',lambda x:x.insert(0,dep))
bad('earlier transaction legitimate mint',prefix=[[dep]])
p=build('missing receipt prefix',prefix=[[]]);p['precedingReceipts']=[];p['precedingProofs']=[];invalid.append(p)
p=build('forged receipt bytes');p['receipt']=p['receipt'][:-2]+'02';invalid.append(p)
p=build('missing absence proof');p['sharesProof']=[];invalid.append(p)
p=build('wrong storage path');p['sharesProof']=p['positionProof'];invalid.append(p)
p=build('wrong linked parent');p['parentHeader']=p['parentHeader'][:-2]+'01';invalid.append(p)
p=build('wrong transaction index');p['transactionIndex']=1;invalid.append(p)
p=build('oversized proof');p['sharesProof']=['0x80']*65;invalid.append(p)
(out/'principal-witness.json').write_text(json.dumps(dict(binding=dict(vault=h(V),manager=h(M),npm=h(N),dex=h(D),token0=h(T0),token1=h(T1),vaultCode=h(VC),managerCode=h(MC)),valid=valid,invalid=invalid),indent=2)+'\n')
print(len(valid),'valid',len(invalid),'rejected cases')
