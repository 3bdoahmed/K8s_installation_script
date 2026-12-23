#!/usr/bin/env bash
# Kubernetes MASTER setup - CentOS Stream 9

set -euo pipefail
trap 'echo "ERROR: script stopped at line $LINENO" >&2' ERR

K8S_MINOR="v1.31"          # same on master and worker
K8S_VERSION="1.31.14"      # same on master and worker

POD_CIDR="10.244.0.0/16"

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

echo "==> [1/8] Kernel modules"
cat > /etc/modules-load.d/kubernetes.conf <<EOF
br_netfilter
ip_vs
ip_vs_rr
ip_vs_wrr
ip_vs_sh
overlay
EOF
while read -r module; do
  modprobe "$module"
done < /etc/modules-load.d/kubernetes.conf

echo "==> [2/8] Sysctl settings"
cat > /etc/sysctl.d/99-kubernetes.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system > /dev/null

echo "==> [3/8] Disable swap"
swapoff -a
cp -n /etc/fstab /etc/fstab.bak
sed -ri '/^[[:space:]]*[^#].*[[:space:]]swap[[:space:]]/ s/^/#/' /etc/fstab

echo "==> [4/8] Disable firewalld"
if systemctl cat firewalld.service &>/dev/null; then
  systemctl disable --now firewalld
fi

echo "==> [5/8] SELinux permissive"
setenforce 0 2>/dev/null || true
sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config

echo "==> [6/8] containerd"
dnf install -y dnf-plugins-core conntrack-tools
dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
dnf install -y containerd.io
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
if ! grep -q 'SystemdCgroup = true' /etc/containerd/config.toml; then
  echo "SystemdCgroup was not set, check /etc/containerd/config.toml" >&2
  exit 1
fi
systemctl enable containerd
systemctl restart containerd

echo "==> [7/8] Kubernetes repo"
cat > /etc/yum.repos.d/kubernetes.repo <<EOF
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
EOF

echo "==> [8/8] kubelet, kubeadm, kubectl"
dnf install -y "kubelet-${K8S_VERSION}" "kubeadm-${K8S_VERSION}" "kubectl-${K8S_VERSION}" \
  --disableexcludes=kubernetes
systemctl enable --now kubelet

# make this node's hostname resolvable
NODE_IP=$(ip -4 route get 1.1.1.1 | grep -oP 'src \K\S+')
if ! grep -qiw "$(hostname)" /etc/hosts; then
  echo "$NODE_IP $(hostname)" >> /etc/hosts
fi

echo "==> kubeadm init"
if [[ -f /etc/kubernetes/admin.conf ]]; then
  echo "Cluster already initialized, skipping"
else
  kubeadm init \
    --apiserver-advertise-address="$NODE_IP" \
    --pod-network-cidr="$POD_CIDR" \
    --kubernetes-version="v${K8S_VERSION}"
fi

echo "==> kubectl config"
TARGET_USER=${SUDO_USER:-root}
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
mkdir -p "$TARGET_HOME/.kube"
cp /etc/kubernetes/admin.conf "$TARGET_HOME/.kube/config"
chown -R "$TARGET_USER:$(id -gn "$TARGET_USER")" "$TARGET_HOME/.kube"

echo "==> Flannel network"
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
kubectl wait --for=condition=Ready "node/$(hostname | tr '[:upper:]' '[:lower:]')" --timeout=300s

echo
echo "Master is ready. Run this on the worker:"
echo "sudo bash k8s-worker.sh $(kubeadm token create --print-join-command)"