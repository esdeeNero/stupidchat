import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]))
from core import Client, b64, un64, vault_open, vault_seal, encode, display_name, has_display_name
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305


class ProtocolTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp=tempfile.TemporaryDirectory()
        server=pathlib.Path(__file__).resolve().parents[2]/"server/server.py"
        cls.process=subprocess.Popen([sys.executable,str(server)],env={
            **os.environ,"PORT":"18789","TIHO_DB":cls.temp.name+"/relay.sqlite3","TIHO_ACCESS_KEY":"desktop-test"},stdout=subprocess.DEVNULL)
        for _ in range(60):
            try:
                cls.client().request("health");return
            except Exception:time.sleep(.1)
        raise RuntimeError("Test relay did not start")

    @classmethod
    def tearDownClass(cls):
        cls.process.terminate();cls.process.wait(timeout=10);cls.temp.cleanup()

    @staticmethod
    def client():
        client=Client(load=False)
        client.config={}
        client.state["server"]="http://127.0.0.1:18789"
        client.state["accessKey"]="desktop-test"
        client.save=lambda:None
        return client

    def test_profile_name_sync_and_legacy_fallback(self):
        self.assertEqual(display_name({'name':'Я'},'@alice'),'@alice')
        self.assertEqual(display_name({'name':' Alice '},'@alice'),'Alice')
        self.assertFalse(has_display_name('   '))
        a=self.client();a.login('name_profile','correct-password-123',True)
        a.set_profile_name('Алиса')
        b=self.client();b.login('name_profile','correct-password-123');b.sync_profile()
        self.assertEqual(b.state['profile']['name'],'Алиса')
        info=b.request('peerbadge/'+b.state['account']['id'],query={'peer':a.state['account']['id']})
        self.assertEqual(info['username'],'name_profile')
        tags=b.request('contacttags/'+b.state['account']['id'],{'ids':[a.state['account']['id']]})['tags'];self.assertEqual(tags[a.state['account']['id']],'name_profile')

    def test_history_merges_devices_and_deletion(self):
        a=self.client();a.state['accessKey']=''
        a.login('history_user','correct-password-123',True)
        a.state['messages']=[{'id':'old','text':'Phone','kind':'text','date':100.0,'mine':True,'data':b64(os.urandom(24000))}]
        a.sync_history()
        b=self.client();b.state['accessKey']='';b.login('history_user','correct-password-123')
        for _ in range(8):b.sync_history()
        self.assertEqual(b.state['messages'][0]['data'],a.state['messages'][0]['data'])
        b.state['messages'][0].update(text='Mac edit',edited=101.0)
        a.state['messages'].append({'id':'new','text':'New','kind':'text','date':102.0,'mine':False})
        b.sync_history()
        for _ in range(8):a.sync_history();b.sync_history()
        self.assertEqual(a.state['messages'][0]['text'],'Mac edit')
        self.assertEqual(len(b.state['messages']),2)
        b.state['messages'][0]['deleted']=True;b.sync_history()
        for _ in range(8):a.sync_history()
        self.assertTrue(a.state['messages'][0]['deleted'])
    def test_502_refreshes_endpoint_and_retries(self):
        import urllib.error,io
        c=self.client();c.state['server']='https://old.invalid'
        def discover(force=False):
            self.assertTrue(force);c.state['server']='https://new.invalid'
        c.discover=discover
        good=io.BytesIO(b'{"ok":true}')
        with patch('urllib.request.urlopen',side_effect=[urllib.error.HTTPError('https://old.invalid',502,'Bad Gateway',{},io.BytesIO(b'gateway')),good]) as request:
            self.assertTrue(c.request('health')['ok'])
            self.assertTrue(request.call_args[0][0].full_url.startswith('https://new.invalid'))
    def test_multiple_chats_isolate_keys_messages_and_authors(self):
        a,b,c=self.client(),self.client(),self.client()
        for user,name in [(a,'multi_alice'),(b,'multi_bob'),(c,'multi_carol')]:user.login(name,'correct-password-123',True)
        a.add_peer(a.lookup('multi_bob'));a.add_peer(a.lookup('multi_carol'))
        b.add_peer(b.lookup('multi_alice'));c.add_peer(c.lookup('multi_alice'))
        bob,carol=a.peers()
        bob=next(p for p in a.peers() if p['id']==b.state['account']['id']);carol=next(p for p in a.peers() if p['id']==c.state['account']['id'])
        self.assertNotEqual(a.shared_key(bob),a.shared_key(carol))
        a.select_peer(bob['id']);a.queue('Only Bob');cipher=un64(a.state['outbox'][0]['body']);mid=a.state['messages'][0]['id']
        with self.assertRaises(Exception):ChaCha20Poly1305(a.shared_key(carol)).decrypt(cipher[:12],cipher[12:],mid.encode())
        a.flush_one();b.poll();self.assertEqual(b.active_messages()[0]['text'],'Only Bob')
        a.select_peer(carol['id']);self.assertFalse(any(m['text']=='Only Bob' for m in a.active_messages()))
        b.queue('From Bob');b.flush_one();a.poll()
        self.assertFalse(any(m['text']=='From Bob' for m in a.active_messages()))
        self.assertTrue(any(m['text']=='From Bob' for m in a.active_messages(bob['id'])))
        a.apply({'id':'forged','kind':'edit','target':mid,'text':'Forged','date':9999999999,'mine':False,'chatID':bob['id']})
        self.assertEqual(next(m for m in a.state['messages'] if m['id']==mid)['text'],'Only Bob')
        a.state['messages'].append({'id':'carol-private','kind':'text','text':'Carol private','date':100.0,'mine':False,'chatID':carol['id']})
        a.apply({'id':'bad-delete','kind':'delete','target':'carol-private','date':101.0,'mine':False,'chatID':bob['id']})
        self.assertFalse(next(m for m in a.state['messages'] if m['id']=='carol-private').get('deleted'))
        with self.assertRaises(ValueError):a.add_peer({**bob,'key':b64(os.urandom(32))})
        for _ in range(12):a.sync_history()
        other=self.client();other.login('multi_alice','correct-password-123')
        for _ in range(12):other.sync_history()
        self.assertEqual(len(other.peers()),2);other.select_peer(bob['id'])
        self.assertTrue(any(m['text']=='Only Bob' for m in other.active_messages()))
        self.assertFalse(any(m['id']=='carol-private' for m in other.active_messages()))
        for _ in range(6):a.sync_history();other.sync_history()
        revision=a.request('selfhistory/'+a.state['account']['id'])['revision']
        a.select_peer(bob['id']);other.select_peer(carol['id'])
        for _ in range(6):a.sync_history();other.sync_history()
        self.assertEqual(a.request('selfhistory/'+a.state['account']['id'])['revision'],revision)
    def test_crypto_matches_swift_cryptokit_vectors(self):
        vector=json.loads(pathlib.Path(__file__).with_name("swift-vectors.json").read_text())
        a=self.client()
        a.state["identity"]=vector["privateA"]
        a.state["account"]={"id":"alice","token":"test"}
        a.state["peer"]={"id":"bob","key":vector["publicB"],"name":"Bob"}
        self.assertEqual(a.shared_key(),un64(vector["sharedKey"]))
        cipher=un64(vector["message"])
        plain=ChaCha20Poly1305(a.shared_key()).decrypt(cipher[:12],cipher[12:],vector["messageID"].encode())
        self.assertEqual(json.loads(plain)["text"],"Сообщение из Swift")
        self.assertEqual(vault_open(vector["vault"],"correct-password-123")["name"],"Swift profile")

    def test_password_vault_rejects_bad_password(self):
        key=os.urandom(32)
        sealed=vault_seal(key,"Test","correct-password-123")
        self.assertEqual(un64(vault_open(sealed,"correct-password-123")["identity"]),key)
        with self.assertRaises(Exception):vault_open(sealed,"incorrect-password-123")

    def test_login_tags_and_encrypted_text_edit_delete(self):
        a,b=self.client(),self.client()
        a.login("desktop_alice","correct-password-123",True)
        b.login("desktop_bob","correct-password-123",True)
        a.add_peer(a.lookup("@desktop_bob"))
        self.assertEqual(len(b.peers()),0)
        a.queue("Секретное сообщение")
        mid=a.state["messages"][0]["id"]
        cipher=un64(a.state["outbox"][0]["body"])
        self.assertNotIn("Секретное".encode(),cipher)
        a.flush_one();b.poll()
        self.assertEqual(a.shared_key(),b.shared_key())
        self.assertEqual(b.state["messages"][0]["text"],"Секретное сообщение")
        a.queue("Изменено",kind="edit",target=mid);a.flush_one();b.poll()
        self.assertEqual(b.state["messages"][0]["text"],"Изменено")
        a.queue(kind="delete",target=mid);a.flush_one();b.poll()
        self.assertTrue(b.state["messages"][0]["deleted"])
        # Login does not require the private registration gate key.
        c=self.client();c.state["accessKey"]=""
        c.login("desktop_alice","correct-password-123")
        self.assertEqual(c.public_key(),a.public_key())
        self.assertEqual(c.state["account"]["id"],a.state["account"]["id"])

    def test_windows_profile_decrypts_account_snapshot(self):
        a=self.client();a.login("desktop_profile","correct-password-123",True)
        import hashlib
        from cryptography.hazmat.primitives.kdf.hkdf import HKDF
        from cryptography.hazmat.primitives import hashes
        key=HKDF(algorithm=hashes.SHA256(),length=32,salt=b"stupidchat-self-profile-v1",info=a.state["account"]["id"].encode()).derive(un64(a.state["identity"]))
        mid="profile-vector";nonce=os.urandom(12)
        profile={"name":"Shared","bio":"Same profile","avatar":b64(os.urandom(18000))}
        body=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,encode({"profile":profile}),mid.encode()))
        pieces=[body[i:i+8192] for i in range(0,len(body),8192)]
        for i,piece in enumerate(pieces):
            a.request("selfchunk/"+a.state["account"]["id"],{"id":mid,"base":0,"index":i,"total":len(pieces),"body":piece})
        for _ in range(10):
            a.sync_profile()
            if a.state["profile"]==profile:break
        self.assertEqual(a.state["profile"],profile)


if __name__=="__main__":unittest.main()
