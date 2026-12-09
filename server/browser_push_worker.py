"""Isolated optional Web Push sender. Receives subscription only on stdin."""
import json,os,sys
from pywebpush import webpush
webpush(subscription_info=json.load(sys.stdin),data=json.dumps({'title':'stupidchat','body':'Новое сообщение'}),vapid_private_key=os.environ['TIHO_WEBPUSH_KEY'],vapid_claims={'sub':'https://esdeenero.github.io/stupidchat/'},timeout=15,ttl=3600)
