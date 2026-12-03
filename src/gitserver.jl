using TOML
using CodecZlib

function gitcmd(config, path)
    cmd = ["git", "-C", path]
    for (key, value) in config.gitconfig
        push!(cmd, "-c")
        push!(cmd, "$(key)=$(value)")
    end
    return Cmd(cmd)
end

function get_local_registry_dir(config)
    dir = joinpath(config.git_clones_dir, "registry")
    return dir
end

function get_local_package_dir(config, uuid)
    dir = joinpath(config.git_clones_dir, "packages", uuid)
    return dir
end

function read_registry_toml(git, toml_path)
    registry_toml = read(`$git cat-file blob @:$(toml_path)`, String)
    return TOML.parse(registry_toml)
end

function get_registries(config, server::GitStorageServer)
    repo = server.url
    registry_dir = get_local_registry_dir(config)
    requested = time()
    return with_repository_lock(registry_dir) do
        if isdir(joinpath(registry_dir, ".git"))
            # Upgrade from LocalPackageServer 0.1.x, which used a clone
            # with workspace.
            rm(registry_dir, recursive = true)
        end
        clone_or_update_repository(config, registry_dir, repo;
                                   requested = requested)
        git = gitcmd(config, registry_dir)
        registry = read_registry_toml(git, "Registry.toml")
        server.uuid = registry["uuid"]
        hash = readchomp(`$git rev-parse --verify HEAD:`)
        return Dict(registry["uuid"] => hash)
    end
end

# Every local clone is shared by all fetch tasks, which run
# concurrently on multiple threads. Running git commands concurrently
# on the same clone breaks it: parallel fetches and config writes
# contend for git's lock files, and a failed update can lead to the
# clone being deleted and recreated while other git processes are
# still reading it. All git commands on a clone must therefore be run
# while holding that clone's lock.
mutable struct RepositoryState
    lock::ReentrantLock
    # `time()` at which the most recent successful update started.
    last_update::Float64
end

const repository_states_lock = ReentrantLock()
const repository_states = Dict{String, RepositoryState}()

function repository_state(path)
    return lock(repository_states_lock) do
        get!(() -> RepositoryState(ReentrantLock(), 0.0),
             repository_states, path)
    end
end

with_repository_lock(f, path) = lock(f, repository_state(path).lock)

function clone_repository(git, repo, path)
    rm(path, recursive = true, force = true)
    @info "Cloning repository" repo=repo Dates.now()
    mkpath(path)
    try
        run(`$git clone --mirror $(repo) $(path)`)
    catch e
        @error "Failed to clone $(repo)." error=e
        rm(path, recursive = true, force = true)
        rethrow(e)
    end
end

# Clone or update a repository according to
# config.repository_clone_strategy.
#
# `requested` is the time at which the caller decided that it needs
# an up to date repository. If another task has started a successful
# update since then, the repository is already as fresh as this call
# would make it, and it is not updated again. This avoids queueing up
# one remote update per concurrent request.
function clone_or_update_repository(config, path, repo, hash = nothing;
                                    requested = time())
    with_repository_lock(path) do
        state = repository_state(path)
        clone_strategy = config.repository_clone_strategy
        git = gitcmd(config, path)
        if clone_strategy == :always || !isdir(path)
            started = time()
            clone_repository(git, repo, path)
            state.last_update = started
            return
        end

        # If hash is not available or no hash was provided, update git
        # repo.
        update_needed = false
        if isnothing(hash)
            update_needed = state.last_update < requested
        else
            try
                read(`$git rev-parse --verify --quiet $(hash)^\{tree\}`)
            catch e
                @info "Hash not available, updating from remote" repo=repo hash=hash Dates.now()
                update_needed = true
            end
        end
        update_needed || return

        started = time()
        try
            # Update the remote URL, in case the repository has moved.
            run(`$git remote set-url origin $(repo)`)
            run(`$git remote update`)
            state.last_update = started
        catch e
            @error "Failed to update $(repo)." error = e
            if clone_strategy == :on_failure
                clone_repository(git, repo, path)
                state.last_update = started
            end
        end
    end
    return
end

function get_resource_from_storage_server!(config, server::GitStorageServer,
                                           resource, io, content::ContentState)
    # Need to be conservative and update the registry in case
    # something has changed. New packages may have appeared or an
    # existing package could have a new URL.
    get_registries(config, server)

    parts = split(resource, "/", keepempty = false)
    registry_dir = get_local_registry_dir(config)
    if parts[1] == "registry"
        repo_dir = registry_dir
        repo = server.url
        uuid = parts[2]
        hash = parts[3]
        uuid != server.uuid && return false
    elseif parts[1] == "package"
        uuid = parts[2]
        hash = parts[3]
        repo = with_repository_lock(registry_dir) do
            registry_git = gitcmd(config, registry_dir)
            # TODO: Cache Registry.toml in memory.
            registry = read_registry_toml(registry_git, "Registry.toml")
            haskey(registry["packages"], uuid) || return nothing
            package_toml = registry["packages"][uuid]["path"] * "/" * "Package.toml"
            package = read_registry_toml(registry_git, package_toml)
            return package["repo"]
        end
        isnothing(repo) && return false
        repo_dir = get_local_package_dir(config, uuid)
        clone_or_update_repository(config, repo_dir, repo, hash)
    elseif parts[1] == "artifact"
        @info "No support for artifacts" Dates.now()
        return false
    else
        @info "Unknown resource $(parts[1])" Dates.now()
        return false
    end

    tar = with_repository_lock(repo_dir) do
        git = gitcmd(config, repo_dir)
        try
            read(`$git rev-parse --verify --quiet $(hash)^\{tree\}`)
        catch
            @error "Hash not available in repository" repo=repo hash=hash Dates.now()
            return nothing
        end
        # Do not allow git on windows to convert line endings in the tarball.
        return read(`$git -c core.autocrlf=false archive $(hash)`)
    end
    # Leave `io` open if the hash is not available, in case a
    # subsequent `StorageServer` has the desired treehash.
    isnothing(tar) && return false

    gzip = transcode(GzipCompressor, tar)
    content.length = length(gzip)
    write(io, gzip)
    close(io)
    return true
end
