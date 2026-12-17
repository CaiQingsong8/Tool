#!/bin/bash
#=============================================================================
# Git 安全防护安装脚本
#
# 用法:
#   在当前项目安装:  bash setup_git_security.sh
#   指定项目安装:    bash setup_git_security.sh /path/to/project
#=============================================================================

HOOK_SOURCE="$(cd "$(dirname "$0")" && pwd)/git-hooks/pre-commit"

install_for_project() {
    local project_dir="$1"

    if [ ! -d "$project_dir/.git" ]; then
        echo "❌ $project_dir 不是 Git 仓库"
        return 1
    fi

    # 安装 pre-commit hook
    if [ -f "$HOME/.git-hooks/pre-commit" ]; then
        cp "$HOME/.git-hooks/pre-commit" "$project_dir/.git/hooks/pre-commit"
    elif [ -f "$HOOK_SOURCE" ]; then
        cp "$HOOK_SOURCE" "$project_dir/.git/hooks/pre-commit"
    else
        echo "❌ 找不到 pre-commit hook 源文件"
        return 1
    fi

    chmod +x "$project_dir/.git/hooks/pre-commit"

    # 确保 .gitignore 有 .env 规则
    local gitignore="$project_dir/.gitignore"
    if [ -f "$gitignore" ]; then
        if ! grep -q "^\.env$" "$gitignore" 2>/dev/null; then
            echo -e "\n# 安全防护" >> "$gitignore"
            echo ".env" >> "$gitignore"
            echo ".env.*" >> "$gitignore"
            echo "!.env.example" >> "$gitignore"
            echo "!.env_example" >> "$gitignore"
            echo "✅ .gitignore 已追加 .env 规则"
        fi
    fi

    echo "✅ $project_dir 安全防护安装完成"
}

main() {
    if [ -n "$1" ]; then
        install_for_project "$1" || return 1
    else
        # 检测常见仓库
        local repos=("$PWD")
        for repo in "${repos[@]}"; do
            install_for_project "$repo" || return 1
        done
    fi

    echo ""
    echo "📋 验证方法:"
    echo "   echo 'sk-test12345fake' > /tmp/test_leak.txt"
    echo "   git add /tmp/test_leak.txt"
    echo "   git commit -m 'test'  # 应被阻止"
    echo "   rm /tmp/test_leak.txt"
}

main "$@"
