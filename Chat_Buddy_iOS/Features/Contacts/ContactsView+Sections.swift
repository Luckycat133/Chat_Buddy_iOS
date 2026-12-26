import SwiftUI

// MARK: - Rows & Action Sheet

struct ContactAvatar: View {
    let name: String

    var body: some View {
        Circle()
            .fill(.quaternary)
            .frame(width: 40, height: 40)
            .overlay(Text(String(name.prefix(1))).font(.headline).foregroundStyle(.secondary))
            .accessibilityHidden(true)
    }
}

struct RequestRow: View {
    let entry: ContactsProjection.Entry
    let isInbound: Bool
    let onDecide: (Bool) -> Void
    @Environment(LocalizationManager.self) private var loc

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatar(name: entry.actorName)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.actorName).font(.headline)
                if let note = entry.note, !note.isEmpty {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            if isInbound {
                Button(loc.t("cloud_contacts_accept")) { onDecide(true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button(loc.t("cloud_contacts_decline")) { onDecide(false) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct OutboundRow: View {
    let entry: ContactsProjection.Entry
    @Environment(LocalizationManager.self) private var loc

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatar(name: entry.actorName)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.actorName).font(.headline)
                Text(loc.t("cloud_contacts_waiting_response"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(loc.t("cloud_contacts_waiting_response"))
        }
        .accessibilityElement(children: .combine)
    }
}

struct ContactRow: View {
    let entry: ContactsProjection.Entry
    let onManage: () -> Void
    @Environment(LocalizationManager.self) private var loc

    var body: some View {
        Button(action: onManage) {
            HStack(spacing: 12) {
                ContactAvatar(name: entry.actorName)
                Text(entry.actorName).font(.headline).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(loc.t("cloud_contacts_manage_hint"))
    }
}

struct DeclinedRow: View {
    let entry: ContactsProjection.Entry
    @Environment(LocalizationManager.self) private var loc

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatar(name: entry.actorName)
            Text(entry.actorName).font(.headline).foregroundStyle(.secondary)
            Spacer()
            Text(loc.t("cloud_contacts_declined_badge"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct BlockedRow: View {
    let entry: ContactsProjection.Entry
    let onUnblock: () -> Void
    @Environment(LocalizationManager.self) private var loc

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatar(name: entry.actorName)
            Text(entry.actorName).font(.headline).foregroundStyle(.secondary)
            Spacer()
            Button(loc.t("cloud_contacts_unblock"), action: onUnblock)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ContactActionSheet: View {
    let entry: ContactsProjection.Entry
    let onAction: (ContactsRepository.RelationshipAction) -> Void
    let onSaveRemark: (String) -> Void
    let onExplainAccountDeletion: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalizationManager.self) private var loc
    @State private var showDeleteConfirm = false
    @State private var remarkDraft = ""
    @State private var remarkSaved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(loc.t("cloud_contacts_manage_title", params: ["name": entry.actorName]))
                .font(.headline)
            Button {
                showDeleteConfirm = true
            } label: {
                actionRow(
                    icon: "person.badge.minus",
                    title: loc.t("cloud_contacts_action_delete"),
                    detail: loc.t("cloud_contacts_action_delete_detail"),
                    role: nil,
                )
            }
            Button {
                onAction(.block)
                dismiss()
            } label: {
                actionRow(
                    icon: "hand.raised",
                    title: loc.t("cloud_contacts_action_block"),
                    detail: loc.t("cloud_contacts_action_block_detail"),
                    role: .destructive,
                )
            }
            Button {
                onExplainAccountDeletion()
                dismiss()
            } label: {
                actionRow(
                    icon: "questionmark.circle",
                    title: loc.t("cloud_contacts_action_account_hint"),
                    detail: loc.t("cloud_contacts_action_account_hint_detail"),
                    role: nil,
                )
            }
            HStack(spacing: 8) {
                TextField(loc.t("cloud_contacts_remark_placeholder"), text: $remarkDraft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    onSaveRemark(remarkDraft)
                    remarkSaved = true
                } label: {
                    Image(systemName: remarkSaved ? "checkmark" : "square.and.pencil")
                }
                .disabled(remarkDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel(loc.t("cloud_contacts_remark_save_a11y"))
            }
            Spacer()
            Button(loc.t("cloud_cancel")) { dismiss() }
                .frame(maxWidth: .infinity)
        }
        .padding()
        .confirmationDialog(
            loc.t("cloud_contacts_delete_confirm_title"),
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible,
        ) {
            Button(loc.t("cloud_contacts_delete_confirm_action"), role: .destructive) {
                onAction(.delete)
                dismiss()
            }
            Button(loc.t("cloud_cancel"), role: .cancel) {}
        } message: {
            Text(loc.t("cloud_contacts_delete_confirm_body"))
        }
    }

    private func actionRow(icon: String, title: String, detail: String, role: ButtonRole?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .frame(width: 24)
                .foregroundStyle(role == .destructive ? Color.red : Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(role == .destructive ? Color.red : Color.primary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
