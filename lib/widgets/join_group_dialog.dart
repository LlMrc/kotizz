import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../theme/app_colors.dart';
import '../l10n/app_localizations.dart';
import '../utils/format_utils.dart';

Future<void> showJoinGroupDialog(
  BuildContext context, {
  VoidCallback? onGroupJoined,
}) async {
  final t = AppLocalizations.of(context)!;
  final codeCtrl = TextEditingController();
  bool isJoining = false;
  String? errorMessage;

  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) => Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 24,
          bottom: MediaQuery.of(ctx).viewInsets.bottom + 32,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AppColors.marigold.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.vpn_key_rounded,
                    color: Color(0xFFB87A1F),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  t.joinSol,
                  style: GoogleFonts.bricolageGrotesque(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: AppColors.ink,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              t.enterInviteCodePrompt,
              style: GoogleFonts.ibmPlexSans(
                fontSize: 13.5,
                color: AppColors.ash,
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: codeCtrl,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              maxLength: 36,
              style: GoogleFonts.ibmPlexMono(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.5,
                color: AppColors.ink,
              ),
              decoration: InputDecoration(
                hintText: 'EX: H7K2P9',
                counterText: '',
                filled: true,
                fillColor: AppColors.white,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: AppColors.paperDim),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: AppColors.marigold, width: 2),
                ),
              ),
            ),
            if (errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                errorMessage!,
                style: GoogleFonts.ibmPlexSans(
                  fontSize: 12.5,
                  color: AppColors.coral,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: isJoining
                    ? null
                    : () async {
                        final code = codeCtrl.text.trim().toUpperCase();
                        if (code.isEmpty) return;

                        setModalState(() {
                          isJoining = true;
                          errorMessage = null;
                        });

                        try {
                          final user = Supabase.instance.client.auth.currentUser;
                          if (user == null) return;

                          // 1. Adhésion via la fonction RPC sécurisée (SECURITY DEFINER)
                          final rpcResult = await Supabase.instance.client.rpc(
                            'join_group_by_code',
                            params: {'p_code': code},
                          );

                          if (rpcResult is! Map) {
                            setModalState(() {
                              isJoining = false;
                              errorMessage = t.invalidInviteCode;
                            });
                            return;
                          }

                          if (rpcResult['success'] != true) {
                            final err = rpcResult['error'];
                            String msg;
                            if (err == 'invalid_code') {
                              msg = t.invalidInviteCode;
                            } else if (err == 'already_member') {
                              msg = t.alreadyMember;
                            } else if (err == 'banned') {
                              msg = 'Vous avez été banni de ce groupe par l\'organisateur.';
                            } else if (err == 'group_full' || err == 'member_limit_reached') {
                              msg = t.groupFull;
                            } else if (err == 'group_closed') {
                              msg = 'Cette tontine est déjà terminée ou archivée.';
                            } else {
                              msg = 'Impossible de rejoindre ce groupe ($err).';
                            }
                            setModalState(() {
                              isJoining = false;
                              errorMessage = msg;
                            });
                            return;
                          }

                          // Notifications via RPC sécurisée create_alert
                          try {
                            final groupId = rpcResult['group_id'] as String?;
                            if (groupId != null) {
                              final groupData = await Supabase.instance.client
                                  .from('groups')
                                  .select('name, max_members, organizer_id')
                                  .eq('id', groupId)
                                  .maybeSingle();
                              final groupName =
                                  (rpcResult['group_name'] as String?) ??
                                      (groupData?['name'] as String?) ??
                                      'la Sòl';
                              final maxMembers =
                                  (groupData?['max_members'] as int?) ?? 5;
                              final organizerId =
                                  (rpcResult['organizer_id'] as String?) ??
                                      (groupData?['organizer_id'] as String?);

                              final profileData = await Supabase.instance.client
                                  .from('profiles')
                                  .select('full_name')
                                  .eq('id', user.id)
                                  .maybeSingle();
                              final newMemberName =
                                  profileData?['full_name'] as String? ??
                                      'Un nouveau membre';

                              if (organizerId != null && organizerId != user.id) {
                                await sendGroupAlert(
                                  userId: organizerId,
                                  groupId: groupId,
                                  type: 'system',
                                  title: '👋 Nouveau membre rejoint',
                                  body: '$newMemberName a rejoint votre Sòl "$groupName".',
                                  dedupeKey: 'group-join:$groupId:${user.id}',
                                );
                              }

                              final allMembersResp = await Supabase.instance.client
                                  .from('group_members')
                                  .select('user_id')
                                  .eq('group_id', groupId)
                                  .neq('status', 'left');
                              final activeMembers = (allMembersResp as List);
                              if (activeMembers.length >= maxMembers) {
                                for (final m in activeMembers) {
                                  final mUid = m['user_id'] as String?;
                                  if (mUid == null) continue;
                                  await sendGroupAlert(
                                    userId: mUid,
                                    groupId: groupId,
                                    type: 'system',
                                    title: '✅ Sòl complète !',
                                    body:
                                        '"$groupName" est complète ($maxMembers membres). Le premier tour peut commencer !',
                                    dedupeKey: 'group-full:$groupId:$mUid',
                                  );
                                }
                              }
                            }
                          } catch (_) {}

                          if (ctx.mounted) {
                            Navigator.of(ctx).pop();
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(t.groupJoinedSuccess),
                                backgroundColor: AppColors.palm,
                                behavior: SnackBarBehavior.floating,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            );
                            onGroupJoined?.call();
                          }
                        } catch (e) {
                          setModalState(() {
                            isJoining = false;
                            errorMessage = '$e';
                          });
                        }
                      },
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.marigold,
                  foregroundColor: AppColors.ink,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: isJoining
                    ? const SizedBox(
                        height: 20,
                        width: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.ink,
                        ),
                      )
                    : Text(
                        t.joinGroupAction,
                        style: GoogleFonts.ibmPlexSans(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
