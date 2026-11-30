import 'package:flutter/material.dart';

import '../models/user.dart';
import '../service/ai_answer.dart';
import '../service/auto_answer.dart';
import '../session/account.dart';

/// AI 答题设置：模型参数 + 按账号开关
class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({super.key});

  @override
  State<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends State<AiSettingsPage> {
  late final TextEditingController _apiKey;
  late final TextEditingController _baseUrl;
  late final TextEditingController _model;
  late final TextEditingController _visionModel;

  @override
  void initState() {
    super.initState();
    final cfg = AiAnswerService().config;
    _apiKey = TextEditingController(text: cfg.apiKey);
    _baseUrl = TextEditingController(text: cfg.baseUrl);
    _model = TextEditingController(text: cfg.model);
    _visionModel = TextEditingController(text: cfg.visionModel);
  }

  @override
  void dispose() {
    _apiKey.dispose();
    _baseUrl.dispose();
    _model.dispose();
    _visionModel.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    await AiAnswerService().updateConfig(AiAnswerConfig(
      apiKey: _apiKey.text.trim(),
      baseUrl: _baseUrl.text.trim(),
      model: _model.text.trim(),
      visionModel: _visionModel.text.trim(),
    ));
    await AutoAnswerEngine().restart();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已保存')));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = AiAnswerService().enabledAccounts;
    // AI 答题只作用于雨课堂账号
    final accounts = AccountManager.accountsOf(true);

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI 答题'),
        backgroundColor: scheme.primary,
        foregroundColor: Colors.white,
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Card(
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: [
                  TextField(
                    controller: _apiKey,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'API 密钥',
                      hintText: 'sk-...',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _baseUrl,
                    decoration: const InputDecoration(
                      labelText: 'API 地址',
                      hintText: 'https://api.deepseek.com',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _model,
                    decoration: const InputDecoration(
                      labelText: '模型名',
                      hintText: 'deepseek-flash',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _visionModel,
                    decoration: const InputDecoration(
                      labelText: '视觉模型名（带图题使用）',
                      hintText: 'deepseek-flash',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _save,
                      child: const Text('保存'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text('按账号开关',
                style: TextStyle(fontSize: 12, color: scheme.outline)),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              '开启后会自动进入课堂答题（进入课堂等同签到），只影响该账号',
              style: TextStyle(fontSize: 11, color: scheme.outline),
            ),
          ),
          for (final user in accounts) _buildAccountSwitch(user, enabled),
          if (accounts.isEmpty)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('暂无账号',
                  style: TextStyle(color: scheme.outline)),
            ),
        ],
      ),
    );
  }

  Widget _buildAccountSwitch(User user, Map<String, bool> enabled) {
    final rain = user.isRainClassroom;
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: SwitchListTile(
        value: enabled[user.requestKey] == true,
        onChanged: (v) async {
          await AiAnswerService().setEnabledFor(user.requestKey, v);
          if (mounted) setState(() {});
        },
        secondary: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: rain ? const Color(0xFF0C447C) : const Color(0xFF085041),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            rain ? '雨课堂' : '学习通',
            style: TextStyle(
              fontSize: 10,
              color: rain ? const Color(0xFFB5D4F4) : const Color(0xFF9FE1CB),
            ),
          ),
        ),
        title: Text(user.name, style: const TextStyle(fontSize: 13)),
        subtitle: Text('ID ${user.uid}',
            style: const TextStyle(fontSize: 11)),
      ),
    );
  }
}
