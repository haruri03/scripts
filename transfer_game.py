import os
import sys
import re
import yaml
import threading
import paramiko
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor, as_completed
from tqdm import tqdm

LOCAL_CONFIG_PATH = Path(__file__).resolve().parent / "configs" / "transfer_game.yaml"

def load_config():
    with LOCAL_CONFIG_PATH.open("r", encoding="utf-8") as config_file:
        config = yaml.safe_load(config_file)

    if not isinstance(config, dict):
        raise ValueError(f"Expected a YAML mapping in {LOCAL_CONFIG_PATH}")

    required_strings = (
        "ssh_host",
        "ssh_user",
        "win_base_dir",
        "steamos_base_dir",
        "config_yaml_path",
    )
    for key in required_strings:
        if not isinstance(config.get(key), str) or not config[key]:
            raise ValueError(f"Missing or invalid '{key}' in {LOCAL_CONFIG_PATH}")

    max_workers = config.get("max_workers")
    if isinstance(max_workers, bool) or not isinstance(max_workers, int) or max_workers < 1:
        raise ValueError(f"'max_workers' must be a positive integer in {LOCAL_CONFIG_PATH}")

    return config

CONFIG = load_config()
SSH_HOST = CONFIG["ssh_host"]
SSH_USER = CONFIG["ssh_user"]
MAX_WORKERS = CONFIG["max_workers"]
WIN_BASE_DIR = CONFIG["win_base_dir"]
STEAMOS_BASE_DIR = CONFIG["steamos_base_dir"]
CONFIG_YAML_PATH = CONFIG["config_yaml_path"]

# 建立 Thread-Local 儲存空間，實現 SFTP 連線重用
thread_local = threading.local()

def get_ssh_client():
    """建立並返回一個已連接的 SSH 用戶端"""
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    
    config_path = os.path.expanduser("~/.ssh/config")
    if os.path.exists(config_path):
        ssh_config = paramiko.SSHConfig()
        with open(config_path, "r", encoding="utf-8") as f:
            ssh_config.parse(f)
        
        host_config = ssh_config.lookup(SSH_HOST)
        hostname = host_config.get("hostname", SSH_HOST)
        username = host_config.get("user", SSH_USER)
        port = int(host_config.get("port", 22))
        
        key_filename = None
        if "identityfile" in host_config:
            raw_identity = host_config["identityfile"]
            key_filename = os.path.expanduser(raw_identity[0] if isinstance(raw_identity, list) else raw_identity)

        ssh.connect(hostname, port=port, username=username, key_filename=key_filename)
    else:
        ssh.connect(SSH_HOST, username=SSH_USER)
        
    return ssh

def get_thread_sftp():
    """取得當前執行緒專屬的 SFTP 管道（若無或連線中斷則新建）"""
    sftp = getattr(thread_local, "sftp", None)
    
    # 檢查連線是否存在且通道/傳輸層仍然有效
    is_alive = False
    if sftp is not None:
        channel = sftp.get_channel()
        if channel and not channel.closed:
            transport = channel.get_transport()
            if transport and transport.is_active():
                is_alive = True

    if not is_alive:
        # 清理舊資源
        if sftp:
            try: sftp.close()
            except Exception: pass
        if hasattr(thread_local, "ssh") and thread_local.ssh:
            try: thread_local.ssh.close()
            except Exception: pass

        # 重新建立連線
        thread_local.ssh = get_ssh_client()
        thread_local.sftp = thread_local.ssh.open_sftp()
        
    return thread_local.sftp

def update_remote_yaml(app_id):
    """更新遠端 config.yaml"""
    ssh = get_ssh_client()
    sftp = ssh.open_sftp()
    
    try:
        try:
            with sftp.file(CONFIG_YAML_PATH, "r") as f:
                config = yaml.safe_load(f.read().decode("utf-8")) or {}
        except IOError:
            config = {}

        if "AdditionalApps" not in config or not isinstance(config["AdditionalApps"], list):
            config["AdditionalApps"] = []

        appid_int = int(app_id)
        if appid_int not in config["AdditionalApps"]:
            config["AdditionalApps"].append(appid_int)
            
            new_yaml = yaml.dump(config, default_flow_style=False, allow_unicode=True)
            with sftp.file(CONFIG_YAML_PATH, "w") as f:
                f.write(new_yaml.encode("utf-8"))
            print(f"\n[YAML] 成功將 AppID {appid_int} 新增至 AdditionalApps。")
        else:
            print(f"\n[YAML] AppID {appid_int} 已存在，跳過修改。")
            
    except Exception as e:
        print(f"\n[YAML 錯誤] 無法更新設定檔: {e}")
    finally:
        sftp.close()
        ssh.close()

def sftp_file_worker(local_file, remote_file, file_size):
    """使用持久化 SFTP 連線傳輸檔案的 Worker"""
    try:
        sftp = get_thread_sftp()
        sftp.put(local_file, remote_file)
        return True, file_size
    except Exception as e:
        # 連線意外中斷時進行一次重試
        try:
            # 強制清空舊連線物件觸發重新連接
            thread_local.sftp = None
            thread_local.ssh = None
            sftp = get_thread_sftp()
            sftp.put(local_file, remote_file)
            return True, file_size
        except Exception as retry_err:
            return False, f"失敗: {os.path.basename(local_file)} -> {retry_err}"

def main():
    if len(sys.argv) > 1:
        game_name = " ".join(sys.argv[1:]).strip()
    else:
        game_name = input("請輸入遊戲資料夾名稱 (例如 Chrono Trigger): ").strip()
        
    if not game_name: 
        print("未輸入遊戲名稱，結束程式。")
        return

    local_game_path = os.path.join(WIN_BASE_DIR, game_name)
    remote_game_path = f"{STEAMOS_BASE_DIR}/{game_name}"
    
    if not os.path.exists(local_game_path):
        print(f"錯誤：本地找不到路徑 {local_game_path}")
        return

    # 1. 解析 AppID
    appid_path = os.path.join(local_game_path, "steam_appid.txt")
    app_id = None
    if os.path.exists(appid_path):
        with open(appid_path, "r", encoding="utf-8") as f:
            app_id = re.sub(r"\D", "", f.read().strip())
        print(f"找到 AppID: {app_id}")

    # 2. 預先掃描本地目錄與檔案，整理目錄樹
    print("\n正在掃描檔案結構...")
    tasks = []
    remote_dirs = set()
    total_bytes = 0
    
    for root, dirs, files in os.walk(local_game_path):
        relative_path = os.path.relpath(root, local_game_path)
        if relative_path == ".":
            current_remote_dir = remote_game_path
        else:
            current_remote_dir = f"{remote_game_path}/{relative_path}".replace("\\", "/")
            
        remote_dirs.add(current_remote_dir)
        
        for file in files:
            local_file_path = os.path.join(root, file)
            remote_file_path = f"{current_remote_dir}/{file}"
            f_size = os.path.getsize(local_file_path)
            total_bytes += f_size
            tasks.append((local_file_path, remote_file_path, f_size))

    # 3. 批次於遠端建立所有所需目錄
    print(f"遠端建立目錄樹中 (共 {len(remote_dirs)} 個資料夾)...")
    ssh = get_ssh_client()
    remote_dirs_list = list(remote_dirs)
    # 分批傳遞以防 shell 命令行過長限制
    chunk_size = 100
    for i in range(0, len(remote_dirs_list), chunk_size):
        chunk = remote_dirs_list[i:i + chunk_size]
        dirs_cmd = " ".join([f"'{d}'" for d in chunk])
        ssh.exec_command(f"mkdir -p {dirs_cmd}")
    ssh.close()

    print(f"掃描完畢：共 {len(tasks)} 個檔案，總大小: {total_bytes / (1024*1024):.2f} MB")

    # 4. 多執行緒平行傳輸 (連線池重用)
    print(f"開始 SFTP 平行快傳 (工作執行緒: {MAX_WORKERS})...")
    
    with tqdm(total=total_bytes, unit='B', unit_scale=True, desc="平行快傳中") as pbar:
        with ThreadPoolExecutor(max_workers=MAX_WORKERS) as executor:
            futures = {
                executor.submit(sftp_file_worker, local, remote, size): size 
                for local, remote, size in tasks
            }
            
            for future in as_completed(futures):
                success, result_data = future.result()
                if success:
                    pbar.update(result_data)
                else:
                    tqdm.write(f"[傳輸失敗] {result_data}")

    print("\n檔案傳輸成功！")

    # 5. 修改遠端 YAML
    if app_id:
        update_remote_yaml(app_id)
    else:
        print("未找到 steam_appid.txt，跳過設定檔修改。")

if __name__ == "__main__":
    main()