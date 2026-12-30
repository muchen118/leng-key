# 我的第一个仓库

这是一个[私有仓库](https://github.com/muchen118/my-first-repo)，用来练习保存文件、查看历史版本，以及在电脑和 GitHub 之间同步改动。默认分支是 `main`。

## 试着保存一次改动

1. 在 GitHub Desktop 左上角选中 `my-first-repo`。按 **Ctrl + Shift + F** 打开仓库文件夹。
2. 用记事本打开 `README.md`，在下面的「练习记录」里添一行，保存文件。
3. 回到 **更改**，点开 `README.md`，检查新增的文字。只勾选这次要保存的文件。
4. 在 **摘要** 填写「添加第一条练习记录」，点击 **提交到 main**。现在可以在 **历史记录** 里找到这个版本。
5. 点击 **推送 origin**，把已提交的改动上传到 GitHub。按 **Ctrl + Shift + G** 打开 GitHub 仓库页面，确认网页上也能看到新内容。

**提交**（Commit）把版本保存在本机。**推送**（Push）把已提交的版本上传到 GitHub。`origin` 是这台电脑给远程仓库起的名字。

## 练习记录

- 创建仓库，添加使用说明。

## 换一台电脑继续

第一次在另一台电脑上使用时，登录同一账号，选择 **文件 → 克隆仓库**（File → Clone repository），选中这个仓库并指定本地文件夹。以后开始工作前，点击 **获取 origin**（Fetch origin）检查更新。如果出现 **拉取 origin**（Pull origin），点击它下载更新。

## 提交前检查

不要提交密码、密钥或含有个人信息的文件。`.gitignore` 会忽略常见的本地配置和临时文件，提交前仍要在 **更改** 中检查文件和内容。

更多操作见 [GitHub Desktop 中文入门指南](https://docs.github.com/zh/desktop/overview/creating-your-first-repository-using-github-desktop)。
