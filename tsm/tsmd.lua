#!/usr/bin/env luajit
-- /etc/tsm/tsmd.lua - theservicemanager daemon
-- "BSD on Linux."

local ffi = require("ffi")

ffi.cdef[[
    typedef int pid_t;
    typedef unsigned int mode_t;
    typedef long time_t;

    int prctl(int option, unsigned long arg2, unsigned long arg3, unsigned long arg4, unsigned long arg5);
    int mount(const char *source, const char *target, const char *filesystemtype, unsigned long mountflags, const void *data);
    pid_t fork(void);
    int execve(const char *pathname, char *const argv[], char *const envp[]);
    pid_t waitpid(pid_t pid, int *wstatus, int options);
    int kill(pid_t pid, int sig);
    pid_t getpid(void);
    pid_t setsid(void);
    int sync(void);
    int mkfifo(const char *pathname, mode_t mode);
    int open(const char *pathname, int flags, ...);
    ssize_t read(int fd, void *buf, size_t count);
    int close(int fd);
    int unlink(const char *pathname);
    int access(const char *pathname, int mode);
    unsigned int usleep(unsigned int usec);
    time_t time(time_t *tloc);
]]

ffi.C.prctl(15, ffi.cast("unsigned long", "tsmd"), 0, 0, 0)

local MS_NOSUID  = 2
local MS_NODEV   = 4
local MS_NOEXEC  = 8
local MS_REMOUNT = 32

local WNOHANG    = 1
local O_RDWR     = 2
local O_NONBLOCK = 2048
local X_OK       = 1
local SIGTERM    = 15
local SIGKILL    = 9

local CONF_PATH   = "/etc/sm.conf"
local CTL_FIFO    = "/run/tsm.ctl"
local STATUS_FILE = "/run/tsm.status"

local services_by_name = {}
local pid_to_name      = {}
local respawn_queue    = {}
local ctl_fd           = -1
local shutting_down    = false

local function log(msg)
    io.write("[tsmd] " .. msg .. "\n")
    io.flush()
end

local function split_words(str)
    local t = {}
    for w in str:gmatch("%S+") do
        table.insert(t, w)
    end
    return t
end

local function is_executable(path)
    return ffi.C.access(path, X_OK) == 0
end

local function parse_conf()
    local parsed = {}
    local order = {}
    local f = io.open(CONF_PATH, "r")
    if not f then
        log("Warning: Config file not found -> " .. CONF_PATH)
        return parsed, order
    end

    for line in f:lines() do
        local clean = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
        if clean ~= "" then
            local name, cmd_part, runtype, state = clean:match("^(%S+)%s%s%s%s%s%s%s+(.-)%s%s%s%s%s%s%s+(%S+)%s%s%s%s%s%s%s+(%S+)$")
            if name and cmd_part and runtype and state then
                local tokens = split_words(cmd_part)
                local bin = tokens[1]
                local args = {}
                for i = 2, #tokens do
                    table.insert(args, tokens[i])
                end
                parsed[name] = {
                    name    = name,
                    path    = bin,
                    args    = args,
                    runtype = runtype,
                    enabled = (state == "enabled"),
                    pid     = nil,
                    status  = "stopped"
                }
                table.insert(order, name)
            else
                log("Warning: Malformed line in sm.conf: " .. clean)
            end
        end
    end
    f:close()
    return parsed, order
end

local function spawn_service(svc)
    if not is_executable(svc.path) then
        log("Warning: Binary not executable -> " .. svc.path)
        svc.status = "error"
        return -1
    end

    local pid = ffi.C.fork()
    if pid == 0 then
        if ctl_fd >= 0 then ffi.C.close(ctl_fd) end
        ffi.C.setsid()

        local argc = #svc.args + 1
        local argv = ffi.new("const char*[?]", argc + 1)
        argv[0] = svc.path
        for i, v in ipairs(svc.args) do
            argv[i] = v
        end
        argv[argc] = nil

        local envp = ffi.new("const char*[4]")
        envp[0] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        envp[1] = "TERM=linux"
        envp[2] = "HOME=/root"
        envp[3] = nil

        ffi.C.execve(svc.path, ffi.cast("char *const*", argv), ffi.cast("char *const*", envp))
        os.exit(127)
    elseif pid > 0 then
        svc.pid = pid
        if svc.runtype == "daemon" then
            svc.status = "running"
            pid_to_name[pid] = svc.name
        else
            svc.status = "executed"
            pid_to_name[pid] = svc.name
        end
        log("Started " .. svc.name .. " (" .. svc.path .. ", PID " .. pid .. ")")
    else
        log("Error: fork() failed for " .. svc.name)
    end
    return pid
end

local function stop_service(name)
    local svc = services_by_name[name]
    if not svc then
        log("Unknown service: " .. tostring(name))
        return
    end
    for i = #respawn_queue, 1, -1 do
        if respawn_queue[i] == name then
            table.remove(respawn_queue, i)
        end
    end
    if svc.pid and svc.pid > 0 then
        log("Stopping " .. svc.name .. " (PID " .. svc.pid .. ")")
        ffi.C.kill(svc.pid, SIGTERM)
        pid_to_name[svc.pid] = nil
        svc.pid = nil
    end
    svc.status = "stopped"
end

local function write_status_file()
    local parsed, order = parse_conf()
    local f = io.open(STATUS_FILE, "w")
    if not f then return end
    for _, name in ipairs(order) do
        local live = services_by_name[name] or parsed[name]
        local boot_flag = parsed[name].enabled and "enabled" or "disabled"
        local pid_str = (live.pid and live.pid > 0) and tostring(live.pid) or "-"
        f:write(string.format("%-18s %-10s %-10s %s\n", name, live.status, boot_flag, pid_str))
    end
    f:close()
end

local function stop_all_and_unmount()
    shutting_down = true
    respawn_queue = {}
    log("Stopping all managed services...")
    for name, svc in pairs(services_by_name) do
        if svc.pid and svc.pid > 0 and svc.runtype == "daemon" then
            log("Stopping " .. name .. " (PID " .. svc.pid .. ")")
            ffi.C.kill(svc.pid, SIGTERM)
        end
    end
    ffi.C.usleep(500000)
    for name, svc in pairs(services_by_name) do
        if svc.pid and svc.pid > 0 and svc.runtype == "daemon" then
            ffi.C.kill(svc.pid, SIGKILL)
        end
    end
    ffi.C.sync()
    os.execute("/bin/sync && /bin/umount -a -r >/dev/null 2>&1")
    log("All services stopped and filesystems synced.")
    ffi.C.unlink(CTL_FIFO)
    os.exit(0)
end

local function early_mount()
    log("Mounting virtual filesystems...")
    ffi.C.mount("proc", "/proc", "proc", MS_NOSUID + MS_NOEXEC + MS_NODEV, nil)
    ffi.C.mount("sysfs", "/sys", "sysfs", MS_NOSUID + MS_NOEXEC + MS_NODEV, nil)
    ffi.C.mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, "mode=0755")

    os.execute("/bin/mkdir -p /dev/pts /dev/shm /tmp")
    ffi.C.mount("devpts", "/dev/pts", "devpts", MS_NOSUID + MS_NOEXEC, "gid=5,mode=620")
    ffi.C.mount("tmpfs", "/dev/shm", "tmpfs", MS_NOSUID + MS_NODEV, "mode=1777")
    ffi.C.mount("tmpfs", "/run", "tmpfs", MS_NOSUID + MS_NODEV, "mode=0755")
    ffi.C.mount("tmpfs", "/tmp", "tmpfs", MS_NOSUID + MS_NODEV, "mode=1777")

    ffi.C.mount(nil, "/", nil, MS_REMOUNT, nil)
    os.execute("/bin/mount -a >/dev/null 2>&1")
end

local function start_udev()
    if not is_executable("/sbin/udevd") then
        log("Warning: /sbin/udevd not found, skipping udev.")
        return
    end
    local pid = ffi.C.fork()
    if pid == 0 then
        local argv = ffi.new("char*[2]")
        argv[0] = ffi.cast("char*", "/sbin/udevd")
        argv[1] = nil
        ffi.C.execve("/sbin/udevd", argv, ffi.C.environ)
        ffi.C._exit(127)
    elseif pid > 0 then
        services_by_name["udevd"] = {
            name = "udevd",
            cmd_part = "/sbin/udevd",
            argv = {"/sbin/udevd"},
            runtype = "daemon",
            enabled = true,
            pid = pid,
            status = "running"
        }
        table.insert(service_order, "udevd")
        os.execute("/sbin/udevadm trigger --type=subsystems --action=add >/dev/null 2>&1")
        os.execute("/sbin/udevadm trigger --type=devices --action=add >/dev/null 2>&1")
        os.execute("/sbin/udevadm settle --timeout=5 >/dev/null 2>&1")
    end
end

local function setup_control_fifo()
    ffi.C.unlink(CTL_FIFO)
    ffi.C.mkfifo(CTL_FIFO, 384) -- 0600
    ctl_fd = ffi.C.open(CTL_FIFO, O_RDWR + O_NONBLOCK)
end

local function process_cli_commands()
    if ctl_fd < 0 then return end
    local buf = ffi.new("char[1024]")
    local n = ffi.C.read(ctl_fd, buf, 1023)
    if n > 0 then
        local data = ffi.string(buf, n)
        for line in data:gmatch("[^\r\n]+") do
            local tokens = split_words(line)
            local cmd = tokens[1]
            local target = tokens[2]

            if cmd == "START" and target then
                local parsed = parse_conf()
                local svc = services_by_name[target] or parsed[target]
                if svc then
                    services_by_name[target] = svc
                    if svc.status ~= "running" then
                        spawn_service(svc)
                    end
                end
            elseif cmd == "STOP" and target then
                stop_service(target)
            elseif cmd == "RESTART" and target then
                stop_service(target)
                ffi.C.usleep(200000)
                local parsed = parse_conf()
                local svc = services_by_name[target] or parsed[target]
                if svc then
                    services_by_name[target] = svc
                    spawn_service(svc)
                end
            elseif cmd == "STATUS" then
                write_status_file()
            elseif cmd == "STOPALL" then
                stop_all_and_unmount()
            end
        end
    end
end

-- === BOOT / SYSINIT ===
early_mount()
start_udev()
setup_control_fifo()

local parsed, order = parse_conf()
for _, name in ipairs(order) do
    local svc = parsed[name]
    services_by_name[name] = svc
    if svc.enabled then
        spawn_service(svc)
    end
end
write_status_file()

-- Bifurcar para devolver el control a SysVinit (si::sysinit)
local bg_pid = ffi.C.fork()
if bg_pid > 0 then
    os.exit(0)


elseif bg_pid < 0 then
    log("Error: fork() failed")
    os.exit(1)
end
ffi.C.setsid()

-- === SUPERVISOR LOOP ===
local status = ffi.new("int[1]")
while true do
    while true do
        local dead = ffi.C.waitpid(-1, status, WNOHANG)
        if dead <= 0 then break end

        local name = pid_to_name[dead]
        if name then
            pid_to_name[dead] = nil
            local svc = services_by_name[name]
            if svc then
                svc.pid = nil
                if svc.runtype == "daemon" and svc.status == "running" and not shutting_down then
                    svc.status = "restarting"
                    log("Service " .. name .. " died (PID " .. dead .. "). Relaunching in 1s...")
                    table.insert(respawn_queue, {
                        name = name,
                        due  = tonumber(ffi.C.time(nil)) + 1
                    })
                elseif svc.runtype == "exec" then
                    svc.status = "done"
                end
            end
        end
    end

    local now = tonumber(ffi.C.time(nil))
    for i = #respawn_queue, 1, -1 do
        local item = respawn_queue[i]
        if now >= item.due then
            table.remove(respawn_queue, i)
            local svc = services_by_name[item.name]
            if svc and svc.status == "restarting" then
                spawn_service(svc)
            end
        end
    end

    pcall(process_cli_commands)
    ffi.C.usleep(50000)
end
