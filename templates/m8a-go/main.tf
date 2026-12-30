# Template: ci-coding-env last updated: 2025-01-18
terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6.0"
    }

  }
}

data "coder_parameter" "namespace" {
  name        = "Namespace"
  type        = "string"
  description = "The namespace to create workspaces in (must exist prior to creating workspaces)"
  mutable     = true
}

data "coder_parameter" "home_disk_size" {
  name        = "Home Disk Size"
  type        = "number"
  description = "How large would you like your home volume to be (in GB)?"
  default     = 3
}

data "coder_parameter" "dotfiles_url" {
  name        = "Dotfiles URL"
  type        = "string"
  description = "The repository containing your dotfiles (optional)."
  default     = "https://github.com/m8a-io/default-dotfiles.git"
  mutable     = true
}

data "coder_parameter" "repo_url" {
  name        = "Repository URL"
  type        = "string"
  description = "The Git repository to clone."
  default     = "https://github.com/m8a-io/platform-ci.git"
  mutable     = true
}

data "coder_parameter" "repo_branch" {
  name        = "Base Branch"
  type        = "string"
  description = "The branch to clone and checkout from."
  default     = "staging"
  mutable     = true
}

data "coder_parameter" "services" {
  name        = "Services"
  type        = "list(string)"
  description = "List of services to create in the format 'service-name:port' (max 3)"
  mutable     = true
}

data "coder_parameter" "cpu" {
  name        = "CPU"
  type        = "string"
  description = "CPU Request/Limit (cores)"
  default     = "2"
  mutable     = true
}

data "coder_parameter" "memory" {
  name        = "Memory"
  type        = "string"
  description = "Memory Request/Limit"
  default     = "2Gi"
  mutable     = true
}

data "coder_parameter" "extra_env" {
  name        = "Extra Env"
  type        = "string"
  description = "JSON map of extra environment variables"
  default     = "{}"
  mutable     = true
}

data "coder_parameter" "container_registries" {
  name        = "Container Registries"
  type        = "string"
  description = "Comma-separated list of container registry URLs the workspace is allowed to publish to (e.g. registry.m8a.io/foundation-images)"
  default     = ""
  mutable     = true
}

locals {
  # Entries are typed by hand ("api:3000, app:9000, "): trim spaces and drop blank items.
  services_list    = [for s in try(jsondecode(data.coder_parameter.services.value), []) : trimspace(s) if trimspace(s) != ""]
  limited_services = slice(local.services_list, 0, min(length(local.services_list), 3))
  extra_env        = try(jsondecode(data.coder_parameter.extra_env.value), {})
}

provider "kubernetes" {
  # Authenticate via ~/.kube/config or a Coder-specific ServiceAccount, depending on admin preferences
  # config_path = var.use_kubeconfig == true ? "~/.kube/config" : null
  config_path = null
}

data "coder_external_auth" "github" {
  id = "github-oauth"
}

data "coder_workspace" "me" {}

data "coder_workspace_owner" "me" {}

resource "coder_agent" "dev" {
  os             = "linux"
  arch           = "amd64"
  dir            = "~/m8a"
  startup_script = <<EOT
    #!/bin/bash

    # home folder can be empty, so copying default bash settings
    if [ ! -f ~/.profile ]; then
      cp /etc/skel/.profile $HOME
    fi
    if [ ! -f ~/.bashrc ]; then
      cp /etc/skel/.bashrc $HOME
    fi


    
    # Ensure .zshrc exists
    if [ ! -f "$HOME/.zshrc" ]; then
        echo 'export ZSH="$HOME/.oh-my-zsh"' > ~/.zshrc
        echo 'ZSH_THEME="spaceship"' >> ~/.zshrc
        echo 'plugins=(git)' >> ~/.zshrc
        echo 'source $ZSH/oh-my-zsh.sh' >> ~/.zshrc
    fi

    # Fix existing .zshrc if it's missing the ZSH export
    if grep -q "source \$ZSH/oh-my-zsh.sh" ~/.zshrc && ! grep -q "export ZSH=" ~/.zshrc; then
        sed -i '1i export ZSH="$HOME/.oh-my-zsh"' ~/.zshrc
    fi

    # Git authenticates through GIT_ASKPASS (set by Coder), which always yields a fresh token
    git config --global fetch.prune true
    
    # set up some git config needed for git to run without issues
    git config --global user.email "${data.coder_workspace_owner.me.email}"
    git config --global user.name "${data.coder_workspace_owner.me.full_name}"

    REPO_URL="${data.coder_parameter.repo_url.value}"
    REPO_BRANCH="${data.coder_parameter.repo_branch.value}"
    CLONE_PATH="/home/dev/m8a"
    
    # Extract Owner and Repo from URL (e.g. https://github.com/owner/repo.git -> owner/repo)
    # This regex handles standard https github urls
    REPO_PATH=$(echo "$REPO_URL" | sed -E 's|https://github.com/([^/]+)/([^/.]+)(\.git)?|\1/\2|')
    
    USER_BRANCH="${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"

    # Check if the variable is empty...
    if [ -z "$REPO_URL" ]; then
      echo "No repository specified!"
      exit 1
    fi

    # Check if the variable is empty...
    if [ -z "$CLONE_PATH" ]; then
      echo "No clone path specified!"
      exit 1
    fi

    # Check if `git` is installed...
    if ! command -v git >/dev/null; then
      echo "Git is not installed!"
      exit 1
    fi

    # -------------------------------------------------------------
    # Dotfiles Logic
    # -------------------------------------------------------------
    DOTFILES_URL="${data.coder_parameter.dotfiles_url.value}"
    DEFAULT_DOTFILES_URL="https://github.com/m8a-io/default-dotfiles.git"

    if [ -n "$DOTFILES_URL" ]; then
        # Check against last known URL
        LAST_URL=""
        if [ -f "$HOME/.dotfiles_url" ]; then
            LAST_URL=$(cat "$HOME/.dotfiles_url")
        fi

        if [ "$DOTFILES_URL" != "$LAST_URL" ]; then
            echo "Dotfiles URL changed from '$LAST_URL' to '$DOTFILES_URL'. Re-installing..."
            
            # Clean up old
            rm -rf "$HOME/.dotfiles" "$HOME/dotfiles"
            
            # Helper to install from default
            install_default() {
                echo "Reverting to default dotfiles..."
                rm -rf "$HOME/dotfiles"
                if git clone "$DEFAULT_DOTFILES_URL" "$HOME/dotfiles"; then
                    if [ -x "$HOME/dotfiles/install.sh" ]; then
                        "$HOME/dotfiles/install.sh"
                    else
                        echo "Error: Default dotfiles missing install.sh!"
                    fi
                else
                    echo "Error: Failed to clone default dotfiles!"
                fi
            }

            # 1. Try to clone user repo
            if git clone "$DOTFILES_URL" "$HOME/dotfiles"; then
                echo "Successfully cloned custom dotfiles."
                
                # 2. Check for install script
                if [ -x "$HOME/dotfiles/install.sh" ]; then
                    echo "Found install.sh, executing..."
                    "$HOME/dotfiles/install.sh"
                elif [ -x "$HOME/dotfiles/setup.sh" ]; then
                    echo "Found setup.sh, executing..."
                    "$HOME/dotfiles/setup.sh"
                elif [ -x "$HOME/dotfiles/bootstrap.sh" ]; then
                    echo "Found bootstrap.sh, executing..."
                    "$HOME/dotfiles/bootstrap.sh"
                else
                    echo "⚠️ Custom dotfiles have no install script."
                    install_default
                fi
            else
                 echo "⚠️ Failed to clone custom dotfiles from $DOTFILES_URL"
                 install_default
            fi

            # Update state
            echo "$DOTFILES_URL" > "$HOME/.dotfiles_url"
            echo "Dotfiles logic complete."
        else
            echo "Dotfiles URL unchanged."
        fi
    fi

    # Fix Zsh permissions to silence "Insecure completion-dependent directories" warnings
    if [ -d "$HOME/.oh-my-zsh" ]; then
        chmod g-w,o-w "$HOME/.oh-my-zsh"
        if [ -d "$HOME/.oh-my-zsh/custom" ]; then
            chmod -R g-w,o-w "$HOME/.oh-my-zsh/custom"
        fi
    fi

    # Check if the directory exists, if not, create it
    if [ ! -d "$CLONE_PATH" ]; then
      echo "Creating directory $CLONE_PATH..."
      mkdir -p "$CLONE_PATH"
    fi

    # Check if the directory is empty...
    if [ -z "$(ls -A "$CLONE_PATH")" ]; then
      echo "Initating repo setup at $CLONE_PATH..."
      # Mark this directory as safe for git operations
      git config --global --add safe.directory /home/dev/m8a

      # Check if the user branch exists remotely
      if git ls-remote --exit-code --heads "$REPO_URL" "$USER_BRANCH" >/dev/null 2>&1; then
        echo "Branch $USER_BRANCH found on remote. Cloning..."
        git clone --quiet --single-branch --branch "$USER_BRANCH" "$REPO_URL" "$CLONE_PATH"
      else
        echo "Branch $USER_BRANCH not found on remote."
        echo "Creating new branch from $REPO_BRANCH..."

        # 1. Clone the base branch (e.g. staging)
        # We perform a full clone of the branch history to ensure we have a valid starting point
        if ! git clone --quiet --single-branch --branch "$REPO_BRANCH" "$REPO_URL" "$CLONE_PATH"; then
            echo "Error: Failed to clone base branch $REPO_BRANCH"
            exit 1
        fi

        cd "$CLONE_PATH"

        # Refspec fix: allow seeing all branches (crucial for tracking the new branch we are about to create)
        git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"

        # 2. Create the new branch
        if ! git checkout -b "$USER_BRANCH"; then
            echo "Error: Failed to create new branch $USER_BRANCH"
            exit 1
        fi

        # 3. Publish to origin
        if ! git push -u origin "$USER_BRANCH"; then
             echo "Error: Failed to push new branch to origin."
             echo "Retrying with verbose output..."
             git push -v -u origin "$USER_BRANCH" || echo "Warning: Push failed. Your changes are local only."
        else
             echo "Successfully published $USER_BRANCH to remote."
        fi
      fi
    else
      echo "$CLONE_PATH already exists, skipping clone!"
    fi

    git config --global --add safe.directory "$CLONE_PATH"

    # Toolchains come from the repository's mise.toml (ADR-INF-007): the rde image has
    # no language runtime. The first start installs them into the home volume; later
    # starts reuse them. Trusting the file is for m8a developers only, until the file
    # is m8a-managed and verified by hash.
    if [ -f "$CLONE_PATH/mise.toml" ]; then
      (cd "$CLONE_PATH" && mise trust mise.toml && mise install) \
        || echo "⚠️ mise install failed: the language toolchain is missing"
    else
      echo "⚠️ No mise.toml in $CLONE_PATH: no language toolchain is installed (ADR-INF-007)"
    fi

    # Clone the docs repo as a SIBLING of the code repo (../m8a-docs), never inside it:
    # build contexts, linters and searches would walk into a nested clone (m8a-docs/ai/README.md).
    # m8a developers only for now.
    DOCS_PATH="$(dirname "$CLONE_PATH")/m8a-docs"
    if [ ! -d "$DOCS_PATH" ]; then
      git clone --quiet https://github.com/m8a-io/docs.git "$DOCS_PATH" || echo "⚠️ Failed to clone docs repo"
    else
      echo "$DOCS_PATH already exists, skipping clone!"
    fi

    # Workspace file with the repo and the docs as two folders (absolute paths).
    printf '{\n  "folders": [\n    { "path": "%s" },\n    { "path": "%s" }\n  ]\n}\n' "$CLONE_PATH" "$DOCS_PATH" > "$HOME/workspace.code-workspace"

    # The m8a CLI is baked into the rde image. Remove a copy an older template downloaded
    # into the home volume: ~/.local/bin comes first on PATH and would shadow the image's CLI.
    mkdir -p $HOME/.local/bin
    rm -f $HOME/.local/bin/m8a

    # install buf CLI
    curl -sSL \
      "https://github.com/bufbuild/buf/releases/download/v1.47.2/buf-$(uname -s)-$(uname -m)" \
      -o "/home/dev/.local/bin/buf" && \
      chmod +x "/home/dev/.local/bin/buf"

    # m8a CLI Wrapper for 'source' command (idempotent)
    if ! grep -q 'command m8a source' ~/.zshrc 2>/dev/null; then
      cat <<'EOF' >> ~/.zshrc
m8a() {
  if [ "$1" = "source" ]; then
    shift
    command m8a source "$@"
    if [ $? -eq 0 ]; then
      echo "✨ Configuration updated. Reloading shell..."
      exec "$SHELL"
    else
      return 1
    fi
  else
    command m8a "$@"
  fi
}
EOF
    fi

    # gh wrapper: GITHUB_TOKEN expires after ~8h, so fetch a fresh token per call (idempotent)
    for rc in ~/.zshrc ~/.bashrc; do
      if ! grep -q 'coder external-auth access-token github-oauth' "$rc" 2>/dev/null; then
        cat <<'EOF' >> "$rc"
gh() { GH_TOKEN="$(coder external-auth access-token github-oauth)" command gh "$@"; }
EOF
      fi
    done

    # Add local bin to PATH (idempotent)
    if ! grep -q 'export PATH=$HOME/.local/bin:$PATH' ~/.zshrc 2>/dev/null; then
      echo 'export PATH=$HOME/.local/bin:$PATH' >> ~/.zshrc
    fi

    # Credentials of this RDE (PLT-038). The ticket comes from "m8a rde ticket", works
    # once and is given as M8A_TICKET in the parameter Extra Env. The credentials are
    # kept in memory only; the line below just loads them.
    for rc in ~/.zshrc ~/.bashrc; do
      if ! grep -q '/dev/shm/m8a/env' "$rc" 2>/dev/null; then
        echo 'if [ -r /dev/shm/m8a/env ]; then . /dev/shm/m8a/env; fi' >> "$rc"
      fi
    done
    if [ -n "$M8A_TICKET" ]; then
      if m8a setup source; then
        nohup m8a setup source --keep >/tmp/m8a-setup-source.log 2>&1 &
      else
        echo "⚠️ This RDE has no credentials. Every start needs a new ticket in Extra Env."
      fi
    fi

    # install and start code-server
    curl -fsSL https://code-server.dev/install.sh | sh -s -- --method=standalone --prefix=/tmp/code-server
    /tmp/code-server/bin/code-server --auth none --port 13337 >/tmp/code-server.log 2>&1 &
  EOT
}

resource "coder_app" "antigravity" {
  agent_id     = coder_agent.dev.id
  slug         = "antigravity"
  display_name = "Antigravity"
  url          = "antigravity://coder.coder-remote/open?owner=${data.coder_workspace_owner.me.name}&workspace=${data.coder_workspace.me.name}&folder=/home/dev/m8a&url=https://coder-zeus.m8a.io"
  icon         = "https://ap2.ch/wp-content/uploads/2025/11/google-antigravity-logo-icon-xxs.png"
  external     = true
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "m8a-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}-home"
    namespace = data.coder_parameter.namespace.value
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "${data.coder_parameter.home_disk_size.value}Gi"
      }
    }
    storage_class_name = "local-path"
  }
  wait_until_bound = false
  lifecycle {
    ignore_changes = [
      spec[0].volume_name,
    ]
  }
}



resource "kubernetes_pod_v1" "dev" {
  count = data.coder_workspace.me.start_count
  metadata {
    name      = "m8a-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
    namespace = data.coder_parameter.namespace.value
    labels = {
      "app.kubernetes.io/name"     = "zeus-dev"
      "app.kubernetes.io/instance" = "zeus-dev-${data.coder_workspace.me.id}"
      "m8a.io/workspace"           = lower(data.coder_workspace.me.name)
    }
  }
  spec {
    service_account_name = "default"
    security_context {
      run_as_user = "1000"
      fs_group    = "1000"
    }
    affinity {
      node_affinity {
        required_during_scheduling_ignored_during_execution {
          node_selector_term {
            match_expressions {
              key      = "dagger.affinity.key"
              operator = "In"
              values   = ["dagger-engine-node"]
            }
          }
        }
      }
    }
    container {
      name              = lower(data.coder_workspace.me.name)
      image             = "m8aio/rde:0.1.2-30001f3"
      image_pull_policy = "IfNotPresent"
      command           = ["sh", "-c", coder_agent.dev.init_script]
      resources {
        requests = {
          "cpu"    = data.coder_parameter.cpu.value
          "memory" = data.coder_parameter.memory.value
        }
        limits = {
          "cpu"    = data.coder_parameter.cpu.value
          "memory" = data.coder_parameter.memory.value
        }
      }
      security_context {
        run_as_user = "1001"
      }
      port {
        # TODO: need to change this to be automated naming
        name           = "m8a-ci-api"
        container_port = 8080
      }
      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.dev.token
      }
      env {
        name  = "GITHUB_TOKEN"
        value = data.coder_external_auth.github.access_token
      }
      env {
        name  = "M8A_CI_PROXY"
        value = "localhost:8081"
      }
      dynamic "env" {
        for_each = local.extra_env
        content {
          name  = env.key
          value = env.value
        }
      }


      volume_mount {
        mount_path = "/home/dev"
        name       = "home"
        read_only  = false
      }
      volume_mount {
        mount_path = "/var/run/buildkit"
        name       = "varrundagger"
        read_only  = false
      }
    }

    container {
      name              = "ci-engine-proxy"
      image             = "m8aio/ci-engine:0.11.2-24bc29b"
      image_pull_policy = "Always"
      command           = ["ci-engine", "proxy"]
      resources {
        requests = {
          "cpu"    = "100m"
          "memory" = "128Mi"
        }
        limits = {
          "cpu"    = "500m"
          "memory" = "512Mi"
        }
      }
      security_context {
        run_as_user = "1001"
      }
      env {
        name  = "_EXPERIMENTAL_DAGGER_CLI_BIN"
        value = "/usr/local/bin/dagger"
      }
      env {
        name  = "DAGGER_BINARY"
        value = "/usr/local/bin/dagger"
      }
      env {
        name  = "_EXPERIMENTAL_DAGGER_RUNNER_HOST"
        value = "tcp://dagger-engine.dagger.svc.cluster.local:1234"
      }
      env {
        name  = "DAGGER_RUNNER_HOST"
        value = "tcp://dagger-engine.dagger.svc.cluster.local:1234"
      }
      env {
        name  = "PORT"
        value = "8081"
      }
      env {
        name  = "HOME"
        value = "/home/dev"
      }
      env {
        name = "GITHUB_APP_ID"
        value_from {
          secret_key_ref {
            name     = "github-app-auth"
            key      = "app-id"
            optional = true
          }
        }
      }
      env {
        name = "GITHUB_APP_PRIVATE_KEY"
        value_from {
          secret_key_ref {
            name     = "github-app-auth"
            key      = "private-key"
            optional = true
          }
        }
      }
      volume_mount {
        mount_path = "/home/dev"
        name       = "home"
        read_only  = false
      }
      volume_mount {
        mount_path = "/var/run/buildkit"
        name       = "varrundagger"
        read_only  = false
      }
      volume_mount {
        name       = "registry-auth-push"
        mount_path = "/var/run/m8a/registry-auth/push"
        read_only  = true
      }
      volume_mount {
        name       = "registry-auth-pull"
        mount_path = "/var/run/m8a/registry-auth/pull"
        read_only  = true
      }
    }

    volume {
      name = "home"
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata.0.name
        read_only  = false

      }
    }
    volume {
      name = "varrundagger"
      host_path {
        path = "/var/run/dagger"
      }
    }
    # Secrets are created by ESO (zeus-dev/ci-registry-*-external-secret.yaml); no sub_path so rotation propagates.
    volume {
      name = "registry-auth-push"
      projected {
        default_mode = "0440"
        sources {
          secret {
            name = "ci-registry-push-m8aio-dockerhub"
            items {
              key  = ".dockerconfigjson"
              path = "m8aio-dockerhub.json"
            }
          }
        }
      }
    }
    volume {
      name = "registry-auth-pull"
      projected {
        default_mode = "0440"
        sources {
          secret {
            name = "ci-registry-pull-dockerhub"
            items {
              key  = ".dockerconfigjson"
              path = "dockerhub-read.json"
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "services" {
  for_each = toset(local.limited_services)

  lifecycle {
    precondition {
      condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?:[0-9]+$", lower(each.value)))
      error_message = "Services entry '${each.value}' is not valid. Use 'name:port' with a name of letters, digits and '-' (for example 'api:3000'), one entry per item."
    }
  }

  metadata {
    name      = "${lower(data.coder_workspace.me.name)}-${lower(split(":", each.value)[0])}"
    namespace = data.coder_parameter.namespace.value
  }
  spec {
    selector = {
      "m8a.io/workspace" = lower(data.coder_workspace.me.name)
    }
    port {
      port        = tonumber(split(":", each.value)[1])
      target_port = tonumber(split(":", each.value)[1])
    }
  }
}

resource "kubernetes_manifest" "ingress_mapping" {
  for_each = toset(local.limited_services)

  computed_fields = ["spec.add_response_headers"]

  manifest = {
    apiVersion = "getambassador.io/v3alpha1"
    kind       = "Mapping"
    metadata = {
      name      = "${lower(data.coder_workspace.me.name)}-${lower(split(":", each.value)[0])}-mapping"
      namespace = data.coder_parameter.namespace.value
      labels = {
        "hostname" = "m8a-io-wildcard-host"
      }
    }
    spec = {
      hostname      = "${lower(data.coder_workspace.me.name)}-${lower(split(":", each.value)[0])}.m8a.io"
      prefix        = "/"
      service       = "${lower(data.coder_workspace.me.name)}-${lower(split(":", each.value)[0])}:${split(":", each.value)[1]}"
      resolver      = "endpoint"
      allow_upgrade = ["websocket"]
    }
  }
}
