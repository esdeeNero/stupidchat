import base64,json,os,subprocess,tempfile,time,unittest,urllib.request,urllib.error
class RelayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp=tempfile.TemporaryDirectory(); cls.proc=subprocess.Popen(['python3',os.path.join(os.path.dirname(__file__),'server.py')],env={**os.environ,'PORT':'18787','TIHO_DB':cls.temp.name+'/db','TIHO_ACCESS_KEY':'test-relay-access'},stdout=subprocess.DEVNULL)
        for _ in range(50):
            try: cls.call('health'); break
            except Exception: time.sleep(.1)
    @classmethod
    def tearDownClass(cls): cls.proc.terminate(); cls.proc.wait(); cls.temp.cleanup()
    @staticmethod
    def call(path,body=None,token=''):
        req=urllib.request.Request('http://127.0.0.1:18787/'+path,data=json.dumps(body).encode() if body is not None else None,headers={'Authorization':'Bearer '+token,'Content-Type':'application/json','X-Tiho-Access':'test-relay-access'})
        with urllib.request.urlopen(req) as r: return json.load(r)
    def test_private_history_chunks_conflict_and_profile_isolation(self):
        a=self.call('register',{});b=self.call('register',{})
        text=base64.b64encode(os.urandom(18000)).decode()
        pieces=[text[i:i+8192] for i in range(0,len(text),8192)]
        for i,piece in enumerate(pieces):
            result=self.call('historychunk/'+a['id'],{'id':'history','base':0,'index':i,'total':len(pieces),'body':piece},a['token'])
        self.assertTrue(result['complete'])
        for action in ('selfhistory','historypiece?revision=1&index=0'):
            path=action.split('?')[0]+'/'+a['id']+('?' + action.split('?')[1] if '?' in action else '')
            with self.assertRaises(urllib.error.HTTPError) as failure:self.call(path,token=b['token'])
            self.assertEqual(failure.exception.code,401);failure.exception.close()
        info=self.call('selfhistory/'+a['id'],token=a['token'])
        self.assertEqual(info['revision'],1)
        restored=''.join(self.call('historypiece/'+a['id']+'?revision=1&index='+str(i),token=a['token'])['body'] for i in range(info['parts']))
        self.assertEqual(restored,text)
        self.assertEqual(self.call('selfprofile/'+a['id'],token=a['token'])['revision'],0)
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('historychunk/'+a['id'],{'id':'stale','base':0,'index':0,'total':1,'body':pieces[0]},a['token'])
        self.assertEqual(failure.exception.code,409);failure.exception.close()
    def test_public_enrollment_needs_no_shared_key(self):
        req=urllib.request.Request('http://127.0.0.1:18787/register?public=1',data=b'{}')
        with urllib.request.urlopen(req) as response:account=json.load(response)
        self.assertTrue(self.call('session/'+account['id'],token=account['token'])['ok'])
    def test_web_cors_and_tunnel_rotation(self):
        from tunnel_health import endpoint_from_line
        self.assertEqual(endpoint_from_line('The free tier: new-server.app.lhr.life is slowed'),'https://new-server.app.lhr.life')
        self.assertEqual(endpoint_from_line('https://initial.app.lhr.life'),'https://initial.app.lhr.life')
        self.assertIsNone(endpoint_from_line('https://attacker.example'))
        req=urllib.request.Request('http://127.0.0.1:18787/auth/login',method='OPTIONS',headers={'Origin':'https://esdeenero.github.io','Access-Control-Request-Headers':'authorization,content-type'})
        with urllib.request.urlopen(req) as response:
            self.assertEqual(response.status,204)
            self.assertEqual(response.headers['Access-Control-Allow-Origin'],'https://esdeenero.github.io')
        req=urllib.request.Request('http://127.0.0.1:18787/health',headers={'Origin':'https://attacker.example'})
        with self.assertRaises(urllib.error.HTTPError) as failure:urllib.request.urlopen(req)
        self.assertEqual(failure.exception.code,403);failure.exception.close()
    def test_each_authenticated_device_gets_its_own_delivery(self):
        a=self.call('register',{})
        signup={'username':'fanout_user','password':'correct-password-123','mailbox':a['id'],'vault':base64.b64encode(os.urandom(128)).decode()}
        first=self.call('auth/signup',signup,token=a['token'])
        second=self.call('auth/login',{'username':'fanout_user','password':'correct-password-123'})
        envelope={'id':'fanout-message','body':base64.b64encode(os.urandom(64)).decode()}
        self.call('send/'+a['id'],envelope)
        self.assertEqual(self.call('inbox/'+a['id'],token=first['token'])['messages'],[envelope])
        self.call('ack/'+a['id'],{'ids':['fanout-message']},first['token'])
        self.assertEqual(self.call('inbox/'+a['id'],token=first['token'])['messages'],[])
        self.assertEqual(self.call('inbox/'+a['id'],token=second['token'])['messages'],[envelope])
    def test_outgoing_mirror_and_media_authorization(self):
        a=self.call('register',{});b=self.call('register',{});c=self.call('register',{})
        text=base64.b64encode(os.urandom(12000)).decode()
        self.call('send/'+b['id'],{'id':'outgoing-mirror','body':text},a['token'])
        self.assertEqual(self.call('inbox/'+a['id'],token=a['token'])['messages'],[])
        mirrored=self.call('inbox/'+a['id']+'?mirror=1&chunked=1&small=1',token=a['token'])['messages']
        self.assertEqual(mirrored[0]['id'],'outgoing-mirror');self.assertTrue(mirrored[0]['outgoing'])
        restored=''.join(self.call('piece/'+a['id']+'?message=outgoing-mirror&small=1&index='+str(i),token=a['token'])['body'] for i in range(mirrored[0]['parts']))
        self.assertEqual(restored,text)
        with self.assertRaises(urllib.error.HTTPError) as error:self.call('piece/'+c['id']+'?message=outgoing-mirror&index=0',token=c['token'])
        self.assertEqual(error.exception.code,404);error.exception.close()
        self.call('ack/'+a['id'],{'ids':['outgoing-mirror']},a['token'])
        self.assertEqual(self.call('inbox/'+a['id']+'?mirror=1',token=a['token'])['messages'],[])
        self.assertEqual(len(self.call('inbox/'+b['id'],token=b['token'])['messages']),1)
    def test_quota_tracks_replace_update_delete_and_duplicates(self):
        import sqlite3
        from quota import TABLES,used
        with sqlite3.connect(self.temp.name+'/db') as db:
            db.execute('PRAGMA recursive_triggers=ON')
            def check():self.assertEqual(used(db),sum(db.execute('SELECT coalesce(sum(length(body)),0) FROM '+t).fetchone()[0] for t in TABLES))
            check()
            db.execute("INSERT INTO messages VALUES ('quota-test','test','abcd',0)");check()
            db.execute("INSERT OR IGNORE INTO messages VALUES ('quota-test','test','abcdef',0)");check()
            db.execute("INSERT OR REPLACE INTO messages VALUES ('quota-test','test','abcdefgh',0)");check()
            db.execute("UPDATE messages SET body='ab' WHERE id='quota-test'");check()
            db.execute("DELETE FROM messages WHERE id='quota-test'");check()
    def test_delivery_auth_ack_and_idempotency(self):
        a=self.call('register',{}); b=self.call('register',{})
        envelope={'id':'unique','body':base64.b64encode(os.urandom(64)).decode()}
        self.call('send/'+b['id'],envelope); self.call('send/'+b['id'],envelope)
        with self.assertRaises(urllib.error.HTTPError) as error: self.call('inbox/'+b['id'],token=a['token'])
        self.assertEqual(error.exception.code,401); error.exception.close()
        self.assertEqual(self.call('inbox/'+b['id'],token=b['token'])['messages'],[envelope])
        self.call('ack/'+b['id'],{'ids':['unique']},b['token'])
        self.assertEqual(self.call('inbox/'+b['id'],token=b['token'])['messages'],[])
    def test_private_gate_and_session(self):
        with self.assertRaises(urllib.error.HTTPError) as error:
            urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:18787/register',data=b'{}'))
        self.assertEqual(error.exception.code,401); error.exception.close()
        a=self.call('register',{})
        self.assertTrue(self.call('session/'+a['id'],token=a['token'])['ok'])
        with self.assertRaises(urllib.error.HTTPError) as error: self.call('session/'+a['id'],token='wrong')
        self.assertEqual(error.exception.code,401); error.exception.close()
    def test_resumable_pieces_and_ack_receipt(self):
        a=self.call('register',{})
        self.assertFalse(self.call('chunk/'+a['id'],{'id':'large-count-boundary','index':0,'total':3000,'body':'YWJj'},token=a['token'])['complete'])
        text=base64.b64encode(os.urandom(50000)).decode();pieces=[text[i:i+32768] for i in range(0,len(text),32768)]
        for index in reversed(range(len(pieces))):
            part={'id':'pieces','index':index,'total':len(pieces),'body':pieces[index]}
            self.call('chunk/'+a['id'],part);self.call('chunk/'+a['id'],part)
        inbox=self.call('inbox/'+a['id']+'?chunked=1',token=a['token'])['messages']
        self.assertEqual(inbox,[{'id':'pieces','body':'','parts':len(pieces)}])
        restored=''.join(self.call('piece/'+a['id']+'?message=pieces&index='+str(i),token=a['token'])['body'] for i in range(len(pieces)))
        self.assertEqual(restored,text)
        compact=self.call('inbox/'+a['id']+'?chunked=1&small=1',token=a['token'])['messages'][0]
        self.assertEqual(compact['parts'],(len(text)+8191)//8192)
        blocks=[self.call('piece/'+a['id']+'?small=1&message=pieces&index='+str(i),token=a['token'])['body'] for i in range(compact['parts'])]
        self.assertLessEqual(max(map(len,blocks)),8192)
        self.assertEqual(''.join(blocks),text)
        self.call('ack/'+a['id'],{'ids':['pieces']},a['token'])
        result=self.call('chunk/'+a['id'],{'id':'pieces','index':0,'total':len(pieces),'body':pieces[0]})
        self.assertTrue(result['complete'])
        self.assertEqual(self.call('inbox/'+a['id'],token=a['token'])['messages'],[])
    def test_password_registration_login_and_revocation(self):
        a=self.call('register',{})
        vault=base64.b64encode(os.urandom(128)).decode()
        signup={'username':'chat_user','password':'correct-password-123','mailbox':a['id'],'vault':vault}
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('auth/signup',signup,token='wrong')
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        registered=self.call('auth/signup',signup,token=a['token'])
        self.assertEqual(registered['id'],a['id'])
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('auth/signup',signup,token=a['token'])
        self.assertEqual(failure.exception.code,409);failure.exception.close()
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('auth/login',{'username':'chat_user','password':'incorrect-password-123'})
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        logged=self.call('auth/login',{'username':'CHAT_USER','password':'correct-password-123'})
        self.assertEqual(logged['vault'],vault)
        self.assertTrue(self.call('session/'+a['id'],token=logged['token'])['ok'])
        self.call('auth/logout',{},token=logged['token'])
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('session/'+a['id'],token=logged['token'])
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        self.assertTrue(self.call('session/'+a['id'],token=registered['token'])['ok'])
        self.assertTrue(self.call('session/'+a['id'],token=a['token'])['ok'])
    def test_account_profile_is_shared_and_revision_safe(self):
        a=self.call('register',{});b=self.call('register',{})
        text=base64.b64encode(os.urandom(18000)).decode()
        pieces=[text[i:i+8192] for i in range(0,len(text),8192)]
        self.assertEqual(self.call('selfprofile/'+a['id'],token=a['token'])['revision'],0)
        for i,body in enumerate(pieces):
            part={'id':'profile-snapshot','base':0,'index':i,'total':len(pieces),'body':body}
            response=self.call('selfchunk/'+a['id'],part,token=a['token'])
        self.assertTrue(response['complete'])
        again=self.call('selfchunk/'+a['id'],part,token=a['token'])
        self.assertEqual(again['revision'],1)
        for _ in range(2):
            info=self.call('selfprofile/'+a['id'],token=a['token'])
            restored=''.join(self.call('selfpiece/'+a['id']+'?revision=1&index='+str(i),token=a['token'])['body'] for i in range(info['parts']))
            self.assertEqual(restored,text)
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('selfprofile/'+a['id'],token=b['token'])
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('selfchunk/'+a['id'],{**part,'id':'stale'},token=a['token'])
        self.assertEqual(failure.exception.code,409);failure.exception.close()
    def test_tag_lookup_and_legacy_recovery_require_both_proofs(self):
        new=self.call('register',{});old=self.call('register',{})
        vault=base64.b64encode(os.urandom(128)).decode()
        login=self.call('auth/signup',{'username':'recover_user','password':'correct-password-123','mailbox':new['id'],'vault':vault},token=new['token'])
        key=base64.b64encode(os.urandom(32)).decode()
        self.call('directory/'+old['id'],{'key':key},token=old['token'])
        envelope={'id':'original-history','body':base64.b64encode(os.urandom(64)).decode()}
        self.call('send/'+old['id'],envelope)
        replacement=base64.b64encode(os.urandom(128)).decode()
        payload={'username':'recover_user','password':'correct-password-123','mailbox':old['id'],'legacyToken':'wrong','vault':replacement}
        with self.assertRaises(urllib.error.HTTPError) as failure:self.call('auth/recover',payload)
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        payload['legacyToken']=old['token']
        recovered=self.call('auth/recover',payload)
        self.assertEqual(recovered['id'],old['id'])
        self.assertEqual(recovered['vault'],replacement)
        # Logging in on a new device only yields a session, never the original device proof.
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.call('auth/recover',{**payload,'legacyToken':recovered['token']})
        self.assertEqual(failure.exception.code,401);failure.exception.close()
        found=self.call('lookup/recover_user?account='+old['id'],token=recovered['token'])
        self.assertEqual(found['id'],old['id']);self.assertEqual(found['key'],key)
        inbox=self.call('inbox/'+old['id'],token=recovered['token'])
        self.assertIn(envelope,inbox['messages'])
        with self.assertRaises(urllib.error.HTTPError) as failure:self.call('session/'+new['id'],token=login['token'])
        self.assertEqual(failure.exception.code,401);failure.exception.close()
    def test_invalid_ciphertext(self):
        a=self.call('register',{})
        with self.assertRaises(urllib.error.HTTPError) as error: self.call('send/'+a['id'],{'id':'bad','body':'!!!'})
        self.assertEqual(error.exception.code,400); error.exception.close()
if __name__=='__main__': unittest.main()
