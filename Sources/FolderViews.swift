import SwiftUI

// MARK: - Mode 1: merge

@MainActor
struct MergeView: View {
    @Bindable var job: FolderJob

    private var ready: Bool { job.source != nil && job.dest != nil && !job.running }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 20) {
                Spacer(minLength: 12)

                HStack(alignment: .center, spacing: 14) {
                    FolderWell(title: "이동할 폴더", hint: "폴더를 끌어다 놓기",
                               url: $job.source, enabled: !job.running)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 22)
                    FolderWell(title: "붙여넣을 폴더", hint: "폴더를 끌어다 놓기",
                               url: $job.dest, enabled: !job.running)
                }

                SafetyNote(lines: [
                    "완전히 같은 파일은 건너뜁니다.",
                    "이름만 같고 내용이 다르면 “이름 (1)”로 나란히 보관합니다.",
                    "양쪽 폴더의 파일을 지우거나 덮어쓰지 않습니다. 복사만 합니다.",
                    "하위 폴더 구조를 그대로 유지하며, 다시 실행해도 중복이 쌓이지 않습니다."
                ])

                if let r = job.report, !r.errors.isEmpty {
                    ErrorList(errors: r.errors)
                }

                Spacer(minLength: 12)
            }
            .padding(.horizontal, 22)

            RunBar(job: job, label: "병합 시작", ready: ready) {
                guard let s = job.source, let d = job.dest else { return }
                job.run { progress, cancelled in
                    try Core.merge(from: s, to: d, progress: progress, isCancelled: cancelled)
                }
            }
        }
        .onChange(of: job.source) { job.reset() }
        .onChange(of: job.dest) { job.reset() }
    }
}

// MARK: - Mode 2: organize

@MainActor
struct OrganizeView: View {
    @Bindable var job: FolderJob

    private var ready: Bool { job.source != nil && !job.running }
    private var cleanURL: URL? { job.source.map(Core.cleanFolderURL) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 20) {
                Spacer(minLength: 12)

                HStack(alignment: .center, spacing: 14) {
                    FolderWell(title: "정리할 폴더", hint: "폴더를 끌어다 놓기",
                               url: $job.source, enabled: !job.running)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 22)
                    FolderWell(title: "정리 완료 폴더", hint: "자동으로 만들어집니다",
                               url: .constant(cleanURL), readOnly: true,
                               icons: ("sparkles", "folder.badge.plus"))
                }

                SafetyNote(lines: [
                    "같은 이름의 JPG + ARW 쌍은 ARW(원본)만 복사합니다.",
                    "짝이 없는 파일은 그대로 복사합니다.",
                    "정리할 폴더는 읽기만 합니다. 아무것도 지우지 않습니다.",
                    "결과는 원본 폴더 바깥의 “…_clean” 폴더에 만들어집니다."
                ])

                if let r = job.report, !r.errors.isEmpty {
                    ErrorList(errors: r.errors)
                }

                Spacer(minLength: 12)
            }
            .padding(.horizontal, 22)

            RunBar(job: job, label: "정리 시작", ready: ready) {
                guard let s = job.source, let d = cleanURL else { return }
                job.run { progress, cancelled in
                    try Core.organize(source: s, dest: d, progress: progress, isCancelled: cancelled)
                }
            }
        }
        .onChange(of: job.source) { job.reset() }
    }
}

@MainActor
struct ErrorList: View {
    let errors: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("건너뛴 항목 \(errors.count)개")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
            ForEach(errors.prefix(4), id: \.self) {
                Text($0).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            if errors.count > 4 {
                Text("외 \(errors.count - 4)개").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card(11)
    }
}
