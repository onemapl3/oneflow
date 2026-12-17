import SwiftUI

struct PrivacyView: View {
    var body: some View {
        List {
            Section("本机的作品") {
                Text("OneFlow 用你选的照片、视频和音乐做稿。项目、合集和稿件保存在本机，原片留在相册。按时间和地点分组或查地名时，可能把照片中的坐标交给 Apple 查询。")
                Text("手动发朋友圈时，图片或视频会存入相簿，文案会复制到剪贴板，由你去微信发布。")
            }
            Section("模型和数据共享") {
                Text("在「设置 → 模型 → 数据共享」查看接收方和途径，或撤回同意。只有你同意后，本机才会向模型服务发送数据。撤回后本机停止发送新的模型请求，已发送的信息无法收回。")
                Text("ChatGPT 的登录和模型请求发给 OpenAI。手机或平板用作发布机时，如未指定线路，默认尝试经服务器连接 OpenAI。转发服务器也能读取请求、回复和授权信息，可能记录设备标识、请求路径、状态和耗时。")
                Text("自选端点会收到请求和令牌，还可能转发给其他服务商。「OpenAI 兼容」只说明接口格式。具体的使用、训练、保留和删除规则取决于服务商、账号和数据设置，请先向提供方核实。")
                Text("写稿会用到项目和合集名称、拍摄日期、地点、胶卷、备注和已有文案。有备注的新稿可能自动生成文案。挑话题会发送标题、正文、地点、已有话题和候选话题。由模型操作或在小红书换号遇阻时用模型辅助，还可能发送界面文字、截图和近期操作。")
                Text("按固定步骤发布也可能用模型挑话题。有可用模型时，小红书和抖音稿默认勾选「带平台推荐话题」，可在稿件中取消。其他发布机的模型和授权由各自设备管理，请同时检查。")
            }
            Section("退出登录和删除端点") {
                Text("登录 ChatGPT 会向 OpenAI 发送安装标识，再次登录时还会带上原账号邮箱。登录资料保存在本机钥匙串。退出后会清除本机令牌，保留邮箱、账号和客户端标识供再次登录。")
                Text("仍同意共享时，退出会尝试撤销 OpenAI 授权。如果已撤回共享或撤销未成功，可在 ChatGPT 设置里断开 OneFlow。")
                Text("删除端点会移除本机配置，并请求从本机钥匙串删除令牌。删除当前端点会切回 ChatGPT 选项。请到服务商处撤销密钥。退出、删除端点和撤回同意都不会清除服务商已收到的历史记录。")
            }
            Section("自动发布") {
                Text("请先核对账号。确认后，本机或配对的发布机会使用目标 App 已登录的账号选图、填稿并点发布。核对账号或操作时会读取昵称、账号和界面文字，也可能截屏识字或提取头像。")
                Text("本机自动发布需要相册完全访问权限。待发内容会临时存入相册，结束后会尝试清理副本。中断时可能有残留，删除的副本还可能留在「最近删除」中。")
                Text("在本机可以点「停止发布」。交给发布机后，点「撤回」并确认显示「已撤回」。只移除发布机，排队和定时的稿件仍可能发出。已发布内容由目标平台保存，请到相应平台删除。")
            }
            Section("操作日志和截图") {
                Text("执行任务的设备可能保存操作日志，包括输入的文案、界面文字、账号、模型回复、图库数量和副本清理情况。只填不发时可能保存发布前的画面。另配的 Mac 发布机也可能保存网页截图和日志。")
                Text("已保存的日志和截图可能长期留在执行设备上，目前没有确认统一的清理期限。删除项目、清理缓存或从服务器删稿都不会清除这些记录。")
            }
            Section("设备和传输") {
                Text("本机回环 VPN 只把指定地址的流量送回本机，用于连接开发者服务。检查服务时，可能从 GitHub 下载开发者磁盘映像。相机用于扫配对码，本地网络用于发现设备和传稿。已配对的移动设备可以在同一 Wi-Fi 下直接传稿。")
                Text("上传中断后，本机可用最近 24 小时的进度记录续传。同网收稿的移动发布机运行维护时，会清理任务目录最后修改已满七天、且已结束或仍在上传的任务。这一期限不适用于操作日志和截图。")
                Text("使用 iCloud 传稿或开启发布机后，iCloud 私有空间可能保存稿件、附件、进度、设备名称、账号昵称和头像、登录状态、二维码及登录或换号请求。")
                Text("发布机收稿后会尝试清理 iCloud 附件。成功的稿件清单通常在结束 10 分钟后清理，失败或取消的在一天后清理，回执在七天后清理。离线或清理失败会延后。设备和账号状态不适用这些期限。")
            }
            if OfficialRelay.offered {
                Section("OneFlow 官方服务器") {
                    Text("OneFlow 官方服务器由 OneFlow 开发者运营，" + OfficialRelay.serverAt + "经 Cloudflare 的网络转发。选用后，不在同一 Wi-Fi 时稿件经它转给你的发布机，同一 Apple 账户的设备经它同步跨设备项目。")
                    Text("用 Apple 登录时，服务器不索取姓名和邮箱。Apple 给的账户编号只保存加盐计算后的摘要，开户时的网络地址也只存摘要、两天后删除。服务器还会保存设备名称和类型、发布机、在线状态和每月用量。")
                    Text("稿件的图片、视频、配乐和封面在发布完成或撤回约 30 分钟后删除，有平台没发出去的约一天后删除，传了没交的约 12 小时后删除。标题、正文、话题和发布结果约 30 天后删除。跨设备项目长期只存目录、缩略图和水印，每人上限 300 MB；原片保存在你的设备上，别的设备要看预览或取原件时才经服务器传一次，副本最多留 30 分钟。")
                    Text("每人每月经服务器传送 30 GB，用完后下月 1 日恢复，在同一 Wi-Fi 时照常直接传。")
                    Text("在「设置 → 传送方式」点「删除官方服务器上的数据」，会删除服务器上这个 Apple 账户的设备、发布机、跨设备项目和还没发完的稿，所有设备随之断开，各设备上的项目和照片不受影响。当月用量记录留到月底。「退出登录」只让这台设备离开，不删除服务器上的数据。")
                }
            }
            Section("自建服务器") {
                Text("接入自建服务器后，设备可能自动加入跨设备空间。服务器会收到设备信息，也能转交稿件、同步进度和共享项目。另配的 Mac 发布机可能读取并复制浏览器中的平台登录信息，也会把经 iCloud 收到的稿件转到自建服务器。")
                Text("实际保留期由部署方决定。随附服务端默认在发布完成或取消约 30 分钟后清理附件，失败附件约一天后清理，任务记录约 30 天后清理。未传完的文件约 12 小时后清理，到期未领取的稿件附件约两天后清理。")
                Text("共享项目的目录、缩略图和编辑信息会留在服务器上。预览和原件按需传输，取回后会请求删除中转副本。可在「设置 → 跨设备项目」关掉共享，请求服务器移除项目。「清理缓存」只清除本机保存的其他设备的缩略图和预览。")
            }
            Section("删除本机数据") {
                Text("删除本机项目会移除该项目和其中的稿件，保留相册原片。你可以在系统设置中撤销权限。「卸载 App」会保留文稿和数据。「删除 App」会连同本机项目等 App 数据一起删除，请先备份需要的作品。")
                Text("删除 App 不会撤回已发布的内容，也不会一并清除相册、其他设备、iCloud、官方服务器或自建服务器上的副本。钥匙串和备份中仍可能留有资料。请分别管理这些副本或向相应服务方申请删除。")
            }
            Section("内测和反馈") {
                Text("测试期间，Apple 自动收集崩溃和使用数据并提供给开发者，无法单独关闭。你也可以主动提交反馈和截图。开发者用这些资料改进 OneFlow，根据加入方式还可能看到你的姓名和邮箱。发送截图前请遮住隐私。")
                Text("Apple 将测试反馈保留一年，崩溃和使用数据可能保留到问题解决。停止测试不会清除全部记录。直接来信、开发者下载的副本和备份不适用这一年期限。")
                Text("在 TestFlight 中打开 OneFlow，可以停止测试或发送 Beta 版反馈。也可通过邀请函中的「联系开发者」提出隐私问题，申请删除开发者收到的个人信息。")
            }
        }
        .navigationTitle("隐私政策")
        .navigationBarTitleDisplayMode(.inline)
        .textSelection(.enabled)
    }
}

struct ModelSharingButton<Label: View>: View {
    var manage = false
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var request: ModelConsent?
    @State private var approved: ModelConsent?
    @ObservedObject private var models = SubscriptionModels.shared

    var body: some View {
        Button {
            let service = ModelConsent.current
            if manage || !service.allowed { request = service } else { action() }
        } label: { label() }
        .sheet(item: $request, onDismiss: {
            defer { approved = nil }
            if approved?.allowed == true { action() }
        }) { service in
            NavigationStack {
                Form {
                    Section("接收方和途径") {
                        switch service {
                        case .endpoint(let endpoint):
                            Text("直接发给你配置的「\(endpoint.name)」\n\(endpoint.address)\n模型 \(endpoint.model)")
                            Text("端点会收到令牌，也可能继续转发。请向端点提供方核实下游服务和保留期。")
                        case .openAI(let relay):
                            if let relay {
                                Text("登录网页直连 OpenAI。模型请求和授权信息经以下服务器转发给 OpenAI，转发方也能读取请求、回复和授权信息。\n\(relay.absoluteString)")
                            } else {
                                Text("直连 OpenAI（ChatGPT）。登录和使用模型会发送账号授权信息。")
                            }
                            Text("登录时会向 OpenAI 发送安装标识，再次登录时还会带上原账号邮箱。")
                        case .unavailable:
                            Text("当前连接方式没有可用地址。请检查端点或转发服务器。")
                        }
                    }
                    Section("这台设备会发送什么") {
                        Text("写稿和挑话题会发送项目和合集名称、拍摄日期、地点、胶卷、备注、稿件文字和候选话题。新建稿件时可能自动写稿，按固定步骤发布也可能挑话题。")
                        Text("由模型操作或辅助小红书换号时，还会发送近期操作、界面文字和截图，可能包含照片、账号和他人的信息。这台设备作为发布机接单时也适用。")
                    }
                    Section {
                        if service.allowed {
                            Button("撤回同意", role: .destructive) {
                                models.withdraw()
                                request = nil
                            }
                            .accessibilityIdentifier("model-share-revoke")
                        } else {
                            Button("同意共享") {
                                models.allow(service)
                                approved = service
                                request = nil
                            }
                            .disabled(service == .unavailable || service != ModelConsent.current)
                            .accessibilityIdentifier("model-share-allow")
                            Button("不同意", role: .cancel) {
                                models.withdraw()
                                request = nil
                            }
                                .accessibilityIdentifier("model-share-decline")
                        }
                    } footer: {
                        Text("可在「设置 → 模型 → 数据共享」撤回。不同意也能手写、编辑和预览。")
                    }
                }
                .navigationTitle("模型数据共享")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { request = nil }
                    }
                }
            }
        }
    }
}
