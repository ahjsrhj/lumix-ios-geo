import SwiftUI

struct ContentView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    header
                    statusCard
                    phaseCard
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Lumix Geo")
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "location.viewfinder")
                .font(.system(size: 54, weight: .medium))
                .foregroundStyle(.tint)

            Text("LUMIX S9 地理信息同步")
                .font(.headline)

            Text("相机未连接时关闭定位，连接后再按需同步坐标。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("当前状态")
                .font(.headline)

            StatusRow(title: "相机", value: "尚未绑定", systemImage: "camera")
            StatusRow(title: "蓝牙", value: "等待接入", systemImage: "antenna.radiowaves.left.and.right")
            StatusRow(title: "GPS", value: "已关闭", systemImage: "location.slash")
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private var phaseCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Phase 0 工程骨架", systemImage: "hammer")
                .font(.headline)

            Text("权限与后台模式已配置。下一步实现 AccessorySetupKit 配对、BLE 握手和 16 字节 GPS 报文写入。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct StatusRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }
}

#Preview {
    ContentView()
}
