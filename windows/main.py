import concurrent.futures
import io
import json
import os
import pathlib
import queue
import sys
import tempfile
import tkinter as tk
from tkinter import ttk, messagebox, filedialog, simpledialog
from PIL import Image, ImageTk
from core import Client, EPOCH, VERSION, dpapi, un64, display_name, has_display_name
import datetime


class App:
    def __init__(self, root):
        self.root=root
        self.prompted_account=None
        self.root.title("stupidchat")
        icon=pathlib.Path(__file__).with_name("icon.png")
        if icon.exists():
            self.icon=tk.PhotoImage(file=str(icon));self.root.iconphoto(True,self.icon)
        self.root.geometry("1020x740")
        self.root.minsize(760,560)
        self.root.configure(bg="#101923")
        self.executor=concurrent.futures.ThreadPoolExecutor(max_workers=1)
        self.results=queue.Queue()
        self.active=0
        self.page="login"
        self.preview_images=[]
        self.client=Client()
        self.status=tk.StringVar(value="Войдите в stupidchat")
        style=ttk.Style()
        style.theme_use("clam")
        style.configure(".",font=("Inter",11),background="#172433",foreground="#ecf1f7",fieldbackground="#101923",bordercolor="#31455a")
        style.configure("TButton",padding=9,background="#247bd0")
        style.map("TButton",background=[("active","#338de2")])
        style.configure("TEntry",padding=8)
        style.configure("Treeview",rowheight=42,background="#101923",fieldbackground="#101923",foreground="#e9f2fc")
        style.configure("Treeview.Heading",background="#1d3043")
        style.map("Treeview",background=[("selected","#245584")])
        self.body=ttk.Frame(root,padding=24);self.body.pack(fill="both",expand=True)
        ttk.Label(root,textvariable=self.status,padding=10).pack(fill="x")
        if self.client.locked:self.show_login()
        else:self.show_chat()
        self.root.after(100,self.drain)
        self.root.after(2000,self.poll)
        self.badge_frame=0
        self.root.after(900,self.animate_badges)
        self.root.protocol("WM_DELETE_WINDOW",self.close)

    def animate_badges(self):
        if self.page=="chat":
            self.badge_frame=(self.badge_frame+1)%3
            frames={"star":["★","✦","★"],"spark":["✦","✧","✦"],"orbit":["◉","◎","◉"]}
            state=self.client.state
            if self.client.subscription.get("premium"):
                glyph=frames.get(self.client.subscription.get("badge"),frames["star"])[self.badge_frame]
                self.profile_label.configure(text=display_name(state.get("profile",{}),"@"+state.get("username",""))+" "+glyph+"  ·  @"+state.get("username",""))
            if self.client.peer_badge.get("premium"):
                glyph=frames.get(self.client.peer_badge.get("badge"),frames["star"])[self.badge_frame]
                peer=state.get("remoteProfile") or state.get("peer") or {}
                self.peer_label.configure(text=display_name(peer,state.get("peer",{}).get("name","Собеседник"))+" "+glyph+(" · в сети" if self.client.online else ""))
        self.root.after(900,self.animate_badges)

    def close(self):
        self.executor.shutdown(wait=False,cancel_futures=True)
        self.root.destroy()

    def submit(self, function, success=None):
        self.active+=1
        self.status.set("Подключаемся…")
        future=self.executor.submit(function)
        future.add_done_callback(lambda f:self.results.put((f,success)))

    def drain(self):
        try:
            while True:
                future,success=self.results.get_nowait();self.active-=1
                try:
                    value=future.result()
                    self.status.set("Сервер доступен")
                    if success:success(value)
                    if self.page=="chat":self.refresh_chat()
                except Exception as error:
                    self.status.set(str(error))
                    if success != self.after_poll:
                        messagebox.showerror("stupidchat",str(error),parent=self.root)
                if self.client.locked and self.page=="chat":self.show_login()
        except queue.Empty:pass
        self.root.after(100,self.drain)

    def poll(self):
        if self.page=="chat" and not self.client.locked and self.active==0:
            # Network failures remain in the status bar; the next poll retries the outbox.
            self.active+=1
            future=self.executor.submit(self.client.poll)
            future.add_done_callback(lambda f:self.results.put((f,self.after_poll)))
        self.root.after(3000,self.poll)

    def after_poll(self,_):
        self.refresh_chat()
        account=self.client.state.get('account',{}).get('id')
        if self.prompted_account!=account:
            self.prompted_account=account
            if not has_display_name(self.client.state.get('profile',{}).get('name')) and messagebox.askyesno('Как к тебе обращаться?','Хочешь установить имя? Пока отображается твой @логин.',parent=self.root):self.edit_name()

    def edit_name(self):
        name=simpledialog.askstring('Имя','Как тебя называть?',parent=self.root)
        if name and name.strip():self.submit(lambda:self.client.set_profile_name(name),lambda _:self.refresh_chat())

    def clear(self):
        for widget in self.body.winfo_children():widget.destroy()
        self.preview_images=[]

    def entry(self,label,value="",secret=False):
        ttk.Label(self.body,text=label).pack(anchor="w",pady=(10,3))
        field=ttk.Entry(self.body,show="•" if secret else "")
        field.insert(0,value);field.pack(fill="x")
        return field

    def show_login(self):
        self.page="login";self.clear()
        ttk.Label(self.body,text="stupidchat",font=("Inter",30,"bold")).pack(anchor="w",pady=(10,16))
        ttk.Label(self.body,text="Один логин для телефона и компьютера").pack(anchor="w",pady=(0,12))
        self.username=self.entry("@логин",self.client.state.get("username",""))
        self.password=self.entry("Пароль · от 12 символов",secret=True)
        self.password.bind("<Return>",lambda _:self.login(False))
        self.username.focus_set()
        row=ttk.Frame(self.body);row.pack(fill="x",pady=20)
        ttk.Button(row,text="Войти",command=lambda:self.login(False)).pack(side="left")
        ttk.Button(row,text="Регистрация",command=lambda:self.login(True)).pack(side="left",padx=12)
        ttk.Label(self.body,text="Войдите под тем же логином, что и на iPhone. Пароль хранится только до завершения входа.",wraplength=850).pack(anchor="w")
        ttk.Button(self.body,text="Настройки подключения",command=self.connection_settings).pack(anchor="w",pady=12)
        ttk.Label(self.body,text="Версия "+VERSION).pack(anchor="w",pady=14)

    def connection_settings(self):
        dialog=tk.Toplevel(self.root);dialog.title("Настройки подключения");dialog.transient(self.root)
        dialog.configure(bg="#172433");dialog.geometry("540x240")
        ttk.Label(dialog,text="Сервер определяется автоматически.",padding=14).pack(anchor="w")
        ttk.Label(dialog,text="Другой сервер (необязательно)").pack(anchor="w",padx=14)
        server=ttk.Entry(dialog);server.insert(0,self.client.state["server"]);server.pack(fill="x",padx=14,pady=8)
        def save():
            if self.active:return
            self.client.state["server"]=server.get().strip()
            self.client.state["manualServer"]=True
            self.client.save();dialog.destroy()
        ttk.Button(dialog,text="Сохранить",command=save).pack(pady=12)

    def login(self,signup):
        if self.active:return
        username=self.username.get();password=self.password.get()
        if signup:
            repeated=simpledialog.askstring("Регистрация","Повторите пароль",show="•",parent=self.root)
            if repeated!=password:
                messagebox.showerror("stupidchat","Пароли не совпадают");return
        def work():
            self.client.login(username,password,signup)
        self.prompted_account=None
        self.submit(work,lambda _:self.show_chat())

    def show_chat(self):
        self.page="chat";self.clear()
        header=ttk.Frame(self.body);header.pack(fill="x",pady=(0,16))
        self.profile_label=ttk.Label(header,text="",font=("Inter",21,"bold"))
        self.profile_label.pack(side="left")
        ttk.Button(header,text="Мой профиль",command=self.show_profile).pack(side="right")
        ttk.Button(header,text="Выйти",command=lambda:self.submit(self.client.logout,lambda _:self.show_login())).pack(side="right",padx=8)
        search=ttk.Frame(self.body);search.pack(fill="x",pady=(0,12))
        self.tag=ttk.Entry(search);self.tag.pack(side="left",fill="x",expand=True)
        self.tag.insert(0,"@")
        ttk.Button(search,text="Найти человека",command=self.find).pack(side="right",padx=(8,0))
        self.chat_picker=ttk.Combobox(self.body,state="readonly")
        self.chat_picker.pack(fill="x",pady=(0,8));self.chat_picker.bind("<<ComboboxSelected>>",self.select_chat)
        self.peer_label=ttk.Label(self.body,text="",font=("Inter",13,"bold"));self.peer_label.pack(anchor="w",pady=8);self.peer_label.bind("<Button-1>",lambda _:self.show_peer_profile());self.peer_label.configure(cursor="hand2")
        frame=ttk.Frame(self.body);frame.pack(fill="both",expand=True)
        self.messages=ttk.Treeview(frame,columns=("author","text","time"),show="headings",selectmode="browse")
        for key,label,width in [("author","От",130),("text","Сообщение",570),("time","Время",95)]:
            self.messages.heading(key,text=label);self.messages.column(key,width=width,stretch=key=="text")
        self.messages.pack(side="left",fill="both",expand=True)
        scrollbar=ttk.Scrollbar(frame,orient="vertical",command=self.messages.yview);scrollbar.pack(side="right",fill="y")
        self.messages.configure(yscrollcommand=scrollbar.set)
        self.messages.bind("<Button-3>",self.context)
        self.messages.bind("<Double-1>",lambda _:self.open_attachment())
        composer=ttk.Frame(self.body);composer.pack(fill="x",pady=(14,0))
        ttk.Button(composer,text="Прикрепить",command=self.attach).pack(side="left")
        self.text=ttk.Entry(composer);self.text.pack(side="left",fill="x",expand=True,padx=10)
        self.text.bind("<Return>",lambda _:self.send())
        ttk.Button(composer,text="Отправить",command=self.send).pack(side="right")
        self.signature=None
        self.refresh_chat();self.text.focus_set()

    def refresh_chat(self):
        if self.page!="chat":return
        state=self.client.state
        self.profile_label.configure(text=display_name(state.get("profile",{}),"@"+state.get("username",""))+(" ★" if self.client.subscription.get("premium") else "")+"  ·  @"+state.get("username",""))
        peer=state.get("remoteProfile") or state.get("peer") or {}
        online=" · в сети" if self.client.online else ""
        self.peer_label.configure(text=display_name(peer,"@"+self.client.peer_badge["username"] if self.client.peer_badge.get("username") else state.get("peer",{}).get("name","Найдите собеседника по @логину"))+(" ✦" if self.client.peer_badge.get("premium") else "")+online)
        peers=self.client.peers();self.chat_ids=[p["id"] for p in peers]
        self.chat_picker["values"]=[display_name(state.get("remoteProfiles",{}).get(p["id"],{}),p["name"]) for p in peers]
        if state.get("peer") and state["peer"]["id"] in self.chat_ids:self.chat_picker.current(self.chat_ids.index(state["peer"]["id"]))
        visible=[m for m in self.client.active_messages() if m["kind"]!="profile" and not m.get("deleted")]
        signature=json.dumps(visible,sort_keys=True)
        if signature==self.signature:return
        self.signature=signature
        selected=self.messages.selection()
        for item in self.messages.get_children():self.messages.delete(item)
        self.visible={m["id"]:m for m in visible}
        for m in visible:
            value=m.get("text") or {"photo":"Фото · двойной клик","video":"Видео · двойной клик","voice":"Голосовое · двойной клик"}.get(m["kind"],"Вложение")
            if m.get("delivery"):value+="  ◷"
            if m.get("edited"):value+="  · изменено"
            stamp=datetime.datetime.fromtimestamp(m["date"]+EPOCH).strftime("%H:%M")
            self.messages.insert("","end",iid=m["id"],values=("Вы" if m["mine"] else display_name(peer,state.get("peer",{}).get("name","Собеседник")),value,stamp))
        if selected and selected[0] in self.visible:self.messages.selection_set(selected[0])
        if visible:self.messages.see(visible[-1]["id"])

    def select_chat(self,_=None):
        index=self.chat_picker.current()
        if not 0<=index<len(self.chat_ids):return
        ident=self.chat_ids[index]
        if self.active:
            self.refresh_chat();return
        def selected(_):
            self.text.delete(0,"end");self.signature=None;self.refresh_chat()
        self.submit(lambda:self.client.select_peer(ident),selected)

    def find(self):
        tag=self.tag.get()
        def found(user):
            if messagebox.askyesno("stupidchat","Добавить "+user["name"]+"? Сверьте код безопасности с собеседником.",parent=self.root):
                self.submit(lambda:self.client.add_peer(user))
        self.submit(lambda:self.client.lookup(tag),found)

    def send(self):
        text=self.text.get()
        if not text.strip():return
        self.submit(lambda:self.client.queue(text),lambda _:self.text.delete(0,"end") if self.text.get()==text else None)

    def attach(self):
        path=filedialog.askopenfilename(parent=self.root,filetypes=[("Фото и медиа","*.jpg *.jpeg *.png *.gif *.mp4 *.mov *.m4a *.mp3 *.wav")])
        if not path:return
        suffix=pathlib.Path(path).suffix.lower()
        kind="photo" if suffix in (".jpg",".jpeg",".png",".gif") else "video" if suffix in (".mp4",".mov") else "voice"
        self.submit(lambda:self.client.queue(kind=kind,data=pathlib.Path(path).read_bytes()))

    def context(self,event):
        item=self.messages.identify_row(event.y)
        if not item:return
        self.messages.selection_set(item)
        m=self.visible[item]
        menu=tk.Menu(self.root,tearoff=False)
        if m.get("text"):menu.add_command(label="Копировать",command=lambda:self.copy(m["text"]))
        if m.get("data"):menu.add_command(label="Открыть вложение",command=self.open_attachment)
        if m["mine"]:
            if m["kind"]=="text":menu.add_command(label="Редактировать",command=lambda:self.edit(m))
            menu.add_command(label="Удалить у обоих",command=lambda:self.delete(m))
        menu.tk_popup(event.x_root,event.y_root)

    def copy(self,text):
        self.root.clipboard_clear();self.root.clipboard_append(text)

    def edit(self,m):
        text=simpledialog.askstring("Редактировать","Текст сообщения",initialvalue=m["text"],parent=self.root)
        if text and text.strip():self.submit(lambda:self.client.queue(text,kind="edit",target=m["id"]))

    def delete(self,m):
        if messagebox.askyesno("stupidchat","Удалить сообщение у обоих?",parent=self.root):
            self.submit(lambda:self.client.queue(kind="delete",target=m["id"]))

    def open_attachment(self):
        selected=self.messages.selection()
        if not selected:return
        m=self.visible[selected[0]]
        if not m.get("data"):return
        data=un64(m["data"])
        suffix={"photo":".png","video":".mp4","voice":".m4a"}.get(m["kind"])
        if not suffix:return
        fd,path=tempfile.mkstemp(prefix="stupidchat-",suffix=suffix);os.close(fd)
        if m["kind"]=="photo":Image.open(io.BytesIO(data)).save(path,format="PNG")
        else:pathlib.Path(path).write_bytes(data)
        if sys.platform=="darwin":
            import subprocess
            subprocess.Popen(["open",path])
        else:os.startfile(path)

    def show_peer_profile(self):
        peer=self.client.state.get('peer')
        if not peer:return
        profile=self.client.state.get('remoteProfile',{});tag=profile.get('username') or self.client.peer_badge.get('username')
        dialog=tk.Toplevel(self.root);dialog.title('Профиль собеседника');dialog.geometry('600x520')
        for field,size in [('banner',(560,180)),('avatar',(100,100))]:
            if profile.get(field):
                try:
                    image=Image.open(io.BytesIO(un64(profile[field])));image.thumbnail(size);photo=ImageTk.PhotoImage(image);self.preview_images.append(photo);ttk.Label(dialog,image=photo).pack(pady=5)
                except Exception:pass
        ttk.Label(dialog,text=display_name(profile,'@'+tag if tag else peer['name']),font=('Inter',24,'bold')).pack(pady=10)
        ttk.Label(dialog,text='@'+tag if tag else (peer['name'] if peer['name'].startswith('@') else 'Логин пока не получен')).pack()
        ttk.Label(dialog,text='В сети' if self.client.online else 'Не в сети').pack(pady=5)
        ttk.Label(dialog,text=profile.get('bio',''),wraplength=540).pack(pady=10)

    def show_profile(self):
        dialog=tk.Toplevel(self.root);dialog.title("Профиль аккаунта");dialog.geometry("600x560")
        profile=self.client.state["profile"]
        ttk.Button(dialog,text="Купить Premium — в разработке",state="disabled").pack(pady=5)
        if self.client.subscription.get("premium"):
            ttk.Label(dialog,text="Premium активен ★").pack()
            badge=ttk.Combobox(dialog,state="readonly",values=["star","spark","orbit"]);badge.set(self.client.subscription.get("badge","star"));badge.pack()
            badge.bind("<<ComboboxSelected>>",lambda _:self.submit(lambda:self.client.request("subscription/"+self.client.state["account"]["id"],{"badge":badge.get()})))
        if self.client.subscription.get("owner"):
            def grant():
                tag=simpledialog.askstring("Бесплатный Premium","@логин получателя",parent=dialog)
                if tag:self.submit(lambda:self.client.request("grantpremium/"+self.client.state["account"]["id"],{"username":tag,"days":30}))
            ttk.Button(dialog,text="Выдать Premium бесплатно",command=grant).pack(pady=5)

        for field,size in [("banner",(560,180)),("avatar",(100,100))]:
            if profile.get(field):
                try:
                    image=Image.open(io.BytesIO(un64(profile[field])));image.thumbnail(size)
                    photo=ImageTk.PhotoImage(image);self.preview_images.append(photo)
                    ttk.Label(dialog,image=photo).pack(pady=5)
                except Exception:pass
        ttk.Label(dialog,text=display_name(profile,"@"+self.client.state["username"]),font=("Inter",24,"bold")).pack(pady=8)
        ttk.Label(dialog,text="@"+self.client.state["username"]).pack()
        ttk.Label(dialog,text=profile.get("bio",""),wraplength=540).pack(pady=10)
        ttk.Button(dialog,text="Изменить имя",command=self.edit_name).pack(pady=5)
        ttk.Label(dialog,text="Имя синхронизируется между устройствами. Аватар и баннер можно изменить с телефона или в веб-приложении.",wraplength=540).pack(pady=10)
        if self.client.state.get("peer"):
            ttk.Label(dialog,text="Код безопасности",font=("Inter",12,"bold")).pack()
            code=ttk.Entry(dialog);code.insert(0,self.client.fingerprint());code.configure(state="readonly");code.pack(fill="x",padx=20)


def self_test():
    from core import vault_seal,vault_open
    import cryptography
    sample=b"stupidchat-storage-test"
    assert dpapi(dpapi(sample),True)==sample
    private=os.urandom(32)
    assert un64(vault_open(vault_seal(private,"Test","correct-password-123"),"correct-password-123")["identity"])==private
    root=tk.Tk();root.withdraw();root.update();root.destroy()
    return 0


if __name__=="__main__":
    try:
        if "--self-test" in sys.argv:sys.exit(self_test())
        root=tk.Tk()
        App(root)
        root.mainloop()
    except Exception as error:
        if "--self-test" in sys.argv:
            pathlib.Path("self-test-error.txt").write_text(str(error));sys.exit(1)
        messagebox.showerror("stupidchat",str(error))
