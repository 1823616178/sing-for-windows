import 'package:chengliu/main.dart';
import 'package:chengliu/models/client_models.dart';
import 'package:chengliu/models/portal.dart';
import 'package:chengliu/state/client_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_client_backend.dart';

Widget _buildApp(FakeClientBackend backend) => ProviderScope(
  overrides: [clientBackendProvider.overrideWithValue(backend)],
  child: const ChengliuApp(enableDesktopHost: false),
);

void main() {
  testWidgets(
    'Unauthenticated welcome view displays public announcements and persists popup dismissal',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend(
        initial: AppSnapshot.empty(),
      );
      backend.publicAnnouncements = [
        PortalAnnouncement(
          id: 'pub-1',
          title: '系统维护公告',
          content: '今晚 23:00 升级维护，期间新注册暂缓',
          level: AnnouncementLevel.maintenance,
          audience: 'public',
          pinned: true,
          popup: true,
          updatedTs: 1800000100,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(1800000100 * 1000),
          read: false,
        ),
      ];

      await tester.pumpWidget(_buildApp(backend));
      await tester.pumpAndSettle();

      // Popup opens automatically for public popup announcement.
      expect(find.text('系统维护公告'), findsWidgets);
      expect(find.text('不再提醒'), findsOneWidget);

      await tester.tap(find.text('不再提醒'));
      await tester.pumpAndSettle();

      // Dismissal token persisted in UserPreferences.
      final snap = await backend.getSnapshot();
      expect(
        snap.preferences.dismissedPublicAnnouncements,
        contains('pub-1:1800000100'),
      );

      // Banner stays visible on the welcome screen and can reopen details.
      expect(find.text('查看公告'), findsOneWidget);
      await tester.tap(find.text('查看公告'));
      await tester.pumpAndSettle();
      expect(find.text('复制正文'), findsOneWidget);
    },
  );

  testWidgets(
    'Authenticated portal shows unread badge, popup reminder, and marks single & all read',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final backend = FakeClientBackend(
        initial: FakeClientBackend.createSampleConnectedSnapshot(portal: true),
      );
      backend.announcements = [
        PortalAnnouncement(
          id: 'ann-urgent',
          title: '紧急线路切换通知',
          content: '请尽快切换至香港新专线',
          level: AnnouncementLevel.urgent,
          audience: 'all',
          pinned: true,
          popup: true,
          updatedTs: 1800000200,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(1800000200 * 1000),
          read: false,
        ),
        PortalAnnouncement(
          id: 'ann-vip',
          title: '研发组扩容完成',
          content: '研发组带宽已提升至 10Gbps',
          level: AnnouncementLevel.info,
          audience: 'groups',
          pinned: false,
          popup: false,
          updatedTs: 1800000150,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(1800000150 * 1000),
          read: false,
        ),
      ];

      await tester.pumpWidget(_buildApp(backend));
      await tester.pumpAndSettle();

      // Popup opens automatically for unread popup announcement.
      expect(find.text('紧急线路切换通知'), findsWidgets);
      expect(find.text('我已知晓（标为已读）'), findsOneWidget);

      await tester.tap(find.text('我已知晓（标为已读）'));
      await tester.pumpAndSettle();

      expect(backend.markedAnnouncementReads.length, 1);
      expect(backend.markedAnnouncementReads.first.ids, ['ann-urgent']);
      expect(backend.markedAnnouncementReads.first.all, isFalse);

      // 1 unread remains (ann-vip).
      expect(find.text('1 条未读'), findsOneWidget);

      // Open Announcement Center from Overview and mark all read.
      await tester.ensureVisible(find.text('查看公告'));
      await tester.tap(find.text('查看公告'));
      await tester.pumpAndSettle();

      expect(find.text('研发组扩容完成'), findsOneWidget);
      expect(find.text('专属分组'), findsOneWidget);
      expect(find.text('全部标为已读'), findsOneWidget);

      await tester.tap(find.text('全部标为已读'));
      await tester.pumpAndSettle();

      expect(backend.markedAnnouncementReads.length, 2);
      expect(backend.markedAnnouncementReads.last.all, isTrue);
      expect(find.text('全部标为已读'), findsNothing);
    },
  );
}
