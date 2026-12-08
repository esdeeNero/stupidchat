"""Native macOS login-Keychain storage for the desktop application's AES key."""
import ctypes
import os

CF = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
SEC = "/System/Library/Frameworks/Security.framework/Security"


def storage_key():
    cf=ctypes.CDLL(CF);sec=ctypes.CDLL(SEC)
    ptr=ctypes.c_void_p
    cf.CFStringCreateWithCString.argtypes=[ptr,ctypes.c_char_p,ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype=ptr
    cf.CFDataCreate.argtypes=[ptr,ptr,ctypes.c_long];cf.CFDataCreate.restype=ptr
    cf.CFDataGetLength.argtypes=[ptr];cf.CFDataGetLength.restype=ctypes.c_long
    cf.CFDataGetBytePtr.argtypes=[ptr];cf.CFDataGetBytePtr.restype=ptr
    cf.CFDictionaryCreateMutable.argtypes=[ptr,ctypes.c_long,ptr,ptr];cf.CFDictionaryCreateMutable.restype=ptr
    cf.CFDictionarySetValue.argtypes=[ptr,ptr,ptr];cf.CFRelease.argtypes=[ptr]
    sec.SecItemCopyMatching.argtypes=[ptr,ctypes.POINTER(ptr)];sec.SecItemCopyMatching.restype=ctypes.c_int32
    sec.SecItemAdd.argtypes=[ptr,ptr];sec.SecItemAdd.restype=ctypes.c_int32
    def constant(name,library=sec):
        return ptr.in_dll(library,name).value
    owned=[]
    def text(value):
        item=cf.CFStringCreateWithCString(None,value.encode(),0x08000100);owned.append(item);return item
    def dictionary():
        key_callbacks=ctypes.addressof(ctypes.c_byte.in_dll(cf,"kCFTypeDictionaryKeyCallBacks"))
        value_callbacks=ctypes.addressof(ctypes.c_byte.in_dll(cf,"kCFTypeDictionaryValueCallBacks"))
        item=cf.CFDictionaryCreateMutable(None,0,key_callbacks,value_callbacks);owned.append(item);return item
    def base():
        item=dictionary()
        for key,value in [
            ("kSecClass",constant("kSecClassGenericPassword")),
            ("kSecAttrService",text("app.tiho.desktop")),
            ("kSecAttrAccount",text("history-aes-key")),
            ("kSecUseDataProtectionKeychain",constant("kCFBooleanFalse",cf))]:
            cf.CFDictionarySetValue(item,constant(key),value)
        return item
    try:
        for attempt in range(2):
            query=base()
            cf.CFDictionarySetValue(query,constant("kSecReturnData"),constant("kCFBooleanTrue",cf))
            result=ptr()
            status=sec.SecItemCopyMatching(query,ctypes.byref(result))
            if status==0:
                try:
                    value=ctypes.string_at(cf.CFDataGetBytePtr(result),cf.CFDataGetLength(result))
                    if len(value)!=32:raise RuntimeError("Некорректный ключ хранилища Mac.")
                    return value
                finally:cf.CFRelease(result)
            if status!=-25300:raise RuntimeError("Keychain: "+str(status))
            value=os.urandom(32)
            data=cf.CFDataCreate(None,ctypes.cast(ctypes.c_char_p(value),ptr),len(value));owned.append(data)
            add=base();cf.CFDictionarySetValue(add,constant("kSecValueData"),data)
            status=sec.SecItemAdd(add,None)
            if status==0:return value
            if status!=-25299:raise RuntimeError("Keychain: "+str(status))
        raise RuntimeError("Повторите открытие хранилища.")
    finally:
        for item in reversed(owned):cf.CFRelease(item)
