import sqlite3,unittest
import subscriptions,browser_push
class SubscriptionSecurityTests(unittest.TestCase):
 def setUp(self):
  self.db=sqlite3.connect(':memory:');self.db.execute('CREATE TABLE logins(username TEXT,mailbox TEXT)');self.db.executemany('INSERT INTO logins VALUES (?,?)',[('owner','owner-id'),('member','member-id')]);subscriptions.schema(self.db);self.db.execute('INSERT INTO subscription_owner VALUES (?)',('owner-id',))
 def tearDown(self):self.db.close()
 def test_only_owner_can_grant_and_owner_is_premium(self):
  self.assertTrue(subscriptions.info(self.db,'owner-id')['premium'])
  self.assertEqual(subscriptions.dispatch(self.db,'grantpremium','member-id','POST',{'username':'owner','days':30})[0],403)
  self.assertFalse(subscriptions.info(self.db,'member-id')['premium'])
  self.assertEqual(subscriptions.dispatch(self.db,'grantpremium','owner-id','POST',{'username':'member','days':30})[0],200)
  self.assertTrue(subscriptions.info(self.db,'member-id')['premium'])
  subscriptions.dispatch(self.db,'subscription','member-id','POST',{'badge':'spark','owner':True})
  self.assertFalse(subscriptions.info(self.db,'member-id')['owner'])
  self.assertEqual(subscriptions.dispatch(self.db,'subscription','member-id','POST',{'badge':'<script>'})[0],400)
 def test_push_rejects_non_vendor_targets(self):
  browser_push.schema(self.db)
  for endpoint in ['http://127.0.0.1/','https://127.0.0.1/','https://fcm.googleapis.com.attacker.test/','https://user:pass@fcm.googleapis.com/']:
   self.assertEqual(browser_push.dispatch(self.db,'owner-id','POST',{'endpoint':endpoint})[0],400)
if __name__=='__main__':unittest.main()
