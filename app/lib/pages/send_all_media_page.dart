import 'package:flutter/material.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/send_all_media/send_all_media_provider.dart';
import 'package:localsend_app/util/favorites.dart';
import 'package:localsend_app/widget/list_tile/device_list_tile.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// Sends every photo and video on the device to one target, batch after batch.
class SendAllMediaPage extends StatefulWidget {
  const SendAllMediaPage({super.key});

  @override
  State<SendAllMediaPage> createState() => _SendAllMediaPageState();
}

class _SendAllMediaPageState extends State<SendAllMediaPage> with Refena {
  bool _wakelockOn = false;

  void _updateWakelock(bool active) {
    if (active == _wakelockOn) {
      return;
    }
    _wakelockOn = active;
    // The screen stays on while sending, so Android does not put the app to sleep.
    WakelockPlus.toggle(enable: active).ignore();
  }

  @override
  void dispose() {
    if (_wakelockOn) {
      WakelockPlus.disable().ignore();
    }
    super.dispose();
  }

  Future<void> _confirmReset(Device target) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('ล้างประวัติ'),
        content: Text('ลืมว่าเคยส่งไฟล์ไหนไปที่ ${target.alias} แล้ว ครั้งหน้าจะส่งใหม่ทั้งหมด'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('ยกเลิก')),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('ล้างประวัติ')),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.notifier(sendAllMediaProvider).resetHistory(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sendAllMediaProvider);
    _updateWakelock(state.isActive);

    return Scaffold(
      appBar: AppBar(title: const Text('ส่งมีเดียทั้งหมด')),
      body: SafeArea(
        child: state.isActive ? _Progress(state: state) : _Idle(state: state, onReset: _confirmReset),
      ),
    );
  }
}

class _Progress extends StatelessWidget {
  final SendAllMediaState state;

  const _Progress({required this.state});

  @override
  Widget build(BuildContext context) {
    final total = state.total;
    final ratio = total == 0 ? null : state.sent / total;
    final String label;
    switch (state.status) {
      case SendAllMediaStatus.loading:
        label = 'กำลังอ่านรายการรูปและวิดีโอ...';
      case SendAllMediaStatus.pausing:
        label = 'กำลังหยุด...';
      default:
        label = 'กำลังส่งไป ${state.target?.alias ?? ''}';
    }

    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(label, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 15),
        LinearProgressIndicator(value: state.status == SendAllMediaStatus.loading ? null : ratio),
        const SizedBox(height: 10),
        if (state.status != SendAllMediaStatus.loading) Text('ส่งแล้ว ${state.sent} / $total · ชุดที่ ${state.batch}'),
        if (state.failedThisRun > 0) Text('ไม่สำเร็จรอบนี้ ${state.failedThisRun} ไฟล์ (จะลองใหม่รอบหน้า)'),
        if (state.waitingReason != null) ...[
          const SizedBox(height: 10),
          Text(state.waitingReason!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
        if (state.limitedAccess) const _LimitedAccessHint(),
        const SizedBox(height: 20),
        const Text('อย่าปิดแอประหว่างส่ง หน้าจอจะเปิดค้างไว้ให้'),
        const SizedBox(height: 20),
        FilledButton.tonal(
          onPressed: state.status == SendAllMediaStatus.pausing ? null : () => context.ref.notifier(sendAllMediaProvider).pause(),
          child: const Text('หยุดชั่วคราว'),
        ),
        _Log(lines: state.log),
      ],
    );
  }
}

class _Idle extends StatelessWidget {
  final SendAllMediaState state;
  final Future<void> Function(Device target) onReset;

  const _Idle({required this.state, required this.onReset});

  @override
  Widget build(BuildContext context) {
    final ref = context.ref;
    final nearbyDevices = ref.watch(nearbyDevicesProvider).allDevices.values;
    final favorites = ref.watch(favoritesProvider);
    final target = state.target;

    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        switch (state.status) {
          SendAllMediaStatus.done => Text('ส่งครบแล้ว ${state.sent} / ${state.total} ไฟล์', style: Theme.of(context).textTheme.titleMedium),
          SendAllMediaStatus.paused => Text(
            'หยุดไว้ที่ ${state.sent} / ${state.total} ไฟล์ แตะเครื่องปลายทางเพื่อส่งต่อ',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          SendAllMediaStatus.error => Text(
            'หยุดเพราะเกิดข้อผิดพลาด: ${state.errorMessage ?? ''}\nแตะเครื่องปลายทางเพื่อส่งต่อจากที่ค้างไว้',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          _ => const SizedBox(),
        },
        if (state.status == SendAllMediaStatus.done && state.failedThisRun > 0)
          Text('ส่งไม่สำเร็จ ${state.failedThisRun} ไฟล์ แตะเครื่องปลายทางอีกครั้งเพื่อลองใหม่'),
        if (state.limitedAccess) const _LimitedAccessHint(),
        const SizedBox(height: 10),
        const Text(
          'ส่งรูปและวิดีโอทั้งหมดในเครื่อง จากเก่าไปใหม่ ทีละชุด ไฟล์ที่ส่งสำเร็จแล้วจะไม่ถูกส่งซ้ำ\n\n'
          'ก่อนเริ่ม: เปิด Quick Save บนเครื่องปลายทาง และปิดการประหยัดแบตเตอรี่ของแอปนี้',
        ),
        const SizedBox(height: 20),
        Text('เลือกเครื่องปลายทาง', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 10),
        if (nearbyDevices.isEmpty) const Text('ยังไม่พบเครื่องในวง LAN เดียวกัน'),
        ...nearbyDevices.map((device) {
          final favorite = favorites.findDevice(device);
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: DeviceListTile(
              device: device,
              isFavorite: favorite != null,
              nameOverride: favorite?.alias,
              onTap: () => ref.notifier(sendAllMediaProvider).start(device).ignore(),
            ),
          );
        }),
        if (target != null) ...[
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => onReset(target),
              child: Text('ล้างประวัติการส่งไป ${target.alias}'),
            ),
          ),
        ],
        _Log(lines: state.log),
      ],
    );
  }
}

/// The run's log, newest first.
class _Log extends StatelessWidget {
  final List<String> lines;

  const _Log({required this.lines});

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) {
      return const SizedBox();
    }
    final style = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('บันทึกการส่ง'),
        children: [
          for (final line in lines.reversed.take(30))
            Align(
              alignment: Alignment.centerLeft,
              child: Text(line, style: style),
            ),
        ],
      ),
    );
  }
}

class _LimitedAccessHint extends StatelessWidget {
  const _LimitedAccessHint();

  @override
  Widget build(BuildContext context) {
    return Text(
      'แอปเข้าถึงได้แค่รูปที่เลือกไว้ ให้สิทธิ์ "ทั้งหมด" ในการตั้งค่าแอปเพื่อส่งครบทุกไฟล์',
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    );
  }
}
