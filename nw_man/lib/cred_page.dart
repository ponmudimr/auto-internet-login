import 'package:flutter/material.dart';
import 'package:nw_man/services/cred_service.dart';

class CredentialsPage extends StatefulWidget {
  const CredentialsPage({super.key});

  @override
  State<CredentialsPage> createState() => _CredentialsPageState();
}

class _CredentialsPageState extends State<CredentialsPage> {
  final _formKey = GlobalKey<FormState>();

  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();

  bool _isLoading = true;
  bool _isSaving = false;
  bool _hasCredentials = false;
  bool _isEditing = false;
  bool _obscurePassword = true;

  @override
  void initState() {
    super.initState();
    _loadCredentials();
  }

  Future<void> _loadCredentials() async {
    try {
      final credentials = await CredentialService.getCredentials();

      if (!mounted) return;

      if (credentials != null) {
        _usernameController.text = credentials['username']!;
        _hasCredentials = true;
      }
    } catch (e) {
      _showMessage('Could not load saved credentials.');
    }

    if (mounted) {
      setState(() {
        _isLoading = false;
      });
    }
  }

  Future<void> _saveCredentials() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() => _isSaving = true);

    try {
      await CredentialService.saveCredentials(
        username: _usernameController.text.trim(),
        password: _passwordController.text,
      );

      if (!mounted) return;

      setState(() {
        _hasCredentials = true;
        _isEditing = false;
      });

      _passwordController.clear();
      _showMessage('Credentials saved successfully.');
    } catch (e) {
      _showMessage('Could not save credentials.');
    }

    if (mounted) {
      setState(() => _isSaving = false);
    }
  }

  Future<void> _deleteCredentials() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete credentials?'),
        content: const Text(
          'Saved Wi-Fi credentials will be removed from this device.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    try {
      await CredentialService.deleteCredentials();

      if (!mounted) return;

      setState(() {
        _hasCredentials = false;
        _isEditing = false;
        _usernameController.clear();
        _passwordController.clear();
      });

      _showMessage('Credentials deleted.');
    } catch (e) {
      _showMessage('Could not delete credentials.');
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final canEdit = !_hasCredentials || _isEditing;

    return Scaffold(
      appBar: AppBar(
        title: const Text('College Wi-Fi Credentials'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(
                Icons.wifi,
                size: 64,
              ),
              const SizedBox(height: 16),

              Text(
                _hasCredentials
                    ? 'Credentials configured'
                    : 'Set up your Wi-Fi login',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge,
              ),

              const SizedBox(height: 8),

              Text(
                _hasCredentials
                    ? 'Your college Wi-Fi credentials are saved on this device.'
                    : 'Enter your college Wi-Fi username and password.',
                textAlign: TextAlign.center,
              ),

              const SizedBox(height: 32),

              TextFormField(
                controller: _usernameController,
                enabled: canEdit,
                decoration: const InputDecoration(
                  labelText: 'Username',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.person),
                ),
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return 'Enter your username';
                  }
                  return null;
                },
              ),

              const SizedBox(height: 16),

              TextFormField(
                controller: _passwordController,
                enabled: canEdit,
                obscureText: _obscurePassword,
                decoration: InputDecoration(
                  labelText: 'Password',
                  border: const OutlineInputBorder(),
                  prefixIcon: const Icon(Icons.lock),
                  suffixIcon: IconButton(
                    onPressed: () {
                      setState(() {
                        _obscurePassword = !_obscurePassword;
                      });
                    },
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility
                          : Icons.visibility_off,
                    ),
                  ),
                ),
                validator: (value) {
                  if (canEdit &&
                      (value == null || value.isEmpty)) {
                    return 'Enter your password';
                  }
                  return null;
                },
              ),

              const SizedBox(height: 24),

              if (canEdit)
                ElevatedButton(
                  onPressed: _isSaving ? null : _saveCredentials,
                  child: _isSaving
                      ? const CircularProgressIndicator()
                      : Text(
                          _hasCredentials
                              ? 'Update credentials'
                              : 'Save credentials',
                        ),
                )
              else
                OutlinedButton.icon(
                  onPressed: () {
                    setState(() {
                      _isEditing = true;
                      _passwordController.clear();
                    });
                  },
                  icon: const Icon(Icons.edit),
                  label: const Text('Edit credentials'),
                ),

              if (_hasCredentials) ...[
                const SizedBox(height: 12),
                TextButton.icon(
                  onPressed: _deleteCredentials,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete credentials'),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.red,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}