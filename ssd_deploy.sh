#!/bin/bash

# Function to display help information
show_help() {
    cat << EOF
Usage: $0 [OPTIONS] [USB_DEVICE] [P3_DEVICE] [P4_DEVICE]

Deploy HVISOR UEFI files to SSD partitions.

Modes:
  1. Automatic mode (no arguments):
     - Automatically mounts /dev/sda1 as USB drive
     - Automatically mounts /dev/nvme0n1p3 and /dev/nvme0n1p4
     - Looks for deploy directory in USB drive

  2. Manual mode (with arguments):
     - Requires USB device, P3 device, and P4 device paths
     - Can use position arguments or option arguments

Position Arguments:
  USB_DEVICE    Block device path for USB drive (e.g., /dev/sda1)
  P3_DEVICE     Block device path for partition 3 (e.g., /dev/nvme0n1p3, /dev/sdb3)
  P4_DEVICE     Block device path for partition 4 (e.g., /dev/nvme0n1p4, /dev/sdb4)

Options:
  -h, --help              Show this help message
  -l, --list              List all available block devices and partitions
  -u, --usb DEVICE        USB device path
  -3, --p3 DEVICE         Partition 3 device path
  -4, --p4 DEVICE         Partition 4 device path

Examples:
  # List all available devices
  $0 --list

  # Automatic mode
  $0

  # Manual mode with position arguments
  $0 /dev/sda1 /dev/nvme0n1p3 /dev/nvme0n1p4

  # Manual mode with option arguments
  $0 --usb /dev/sda1 --p3 /dev/sdb3 --p4 /dev/sdb4

Requirements:
  - USB device must contain a 'deploy' directory with:
    * HVISOR_UEFI.EFI
    * DEPLOY_OVERLAY/
    * root_linux_kernel_modules_6_11_6/lib/modules/
  - Partition 3 must be formatted as FAT32 (vfat)
  - Partition 4 must be formatted as ext4

EOF
}

# Function to list all available block devices and partitions
list_devices() {
    # Check if lsblk is available
    if ! command -v lsblk >/dev/null 2>&1; then
        echo "Error: lsblk command not found. Please install util-linux package."
        exit 1
    fi
    
    echo "Available Partitions:"
    echo ""
    
    # Show only partitions using list format with TYPE column
    lsblk -lno NAME,TYPE,FSTYPE,LABEL,SIZE,MOUNTPOINT -p 2>/dev/null | \
        awk '$2=="part" {printf "%-20s %-10s %-15s %-10s %s\n", $1, $3, $4, $5, $6}' | \
        sed '1i\DEVICE               FSTYPE     LABEL          SIZE       MOUNTPOINT\n--------------------------------------------------------------------------------'
    
    echo ""
    echo "Usage: $0 --usb <device> --p3 <device> --p4 <device>"
}

# Function to mount drive
mount_drive() {
    local drive="$1"
    local mount_point="$2"
    
    # Create mount point if it doesn't exist
    mkdir -p "$mount_point"
    
    # Try to mount the drive
    if mount "$drive" "$mount_point"; then
        echo "Successfully mounted $drive to $mount_point"
        return 0
    else
        echo "Failed to mount $drive"
        return 1
    fi
}

# Function to check partition format
check_partition_format() {
    local partition="$1"
    local expected_format="$2"
    local current_format=$(lsblk -no FSTYPE "$partition")
    
    if [ "$current_format" != "$expected_format" ]; then
        echo "Error: Partition $partition has incorrect format. Expected: $expected_format, Found: $current_format"
        return 1
    fi
    return 0
}

# Function to check if device exists and is accessible
check_device() {
    local device="$1"
    if [ ! -b "$device" ]; then
        echo "Error: Device $device does not exist or is not a block device"
        return 1
    fi
    return 0
}

# Function to cleanup mount points
cleanup() {
    echo "Cleaning up mount points..."
    for mount_point in "$PARTITION3_MOUNTPOINT" "$PARTITION4_MOUNTPOINT" "$USB_MOUNTPOINT"; do
        if mountpoint -q "$mount_point"; then
            umount "$mount_point" 2>/dev/null
        fi
        if [ -d "$mount_point" ]; then
            rmdir "$mount_point" 2>/dev/null
        fi
    done
}

# Create temporary mount points
PARTITION3_MOUNTPOINT="/tmp/hvisor_p3_$$"
PARTITION4_MOUNTPOINT="/tmp/hvisor_p4_$$"
USB_MOUNTPOINT="/tmp/hvisor_usb_$$"

# Initialize variables
USB_DEVICE=""
P3_DEVICE=""
P4_DEVICE=""

# Parse command line arguments - handle help and list first (no cleanup needed)
if [ $# -eq 0 ]; then
    # Automatic mode - no arguments provided
    USB_DEVICE="/dev/sda1"
    P3_DEVICE="/dev/nvme0n1p3"
    P4_DEVICE="/dev/nvme0n1p4"
    echo "No arguments provided. Performing automatic mounting..."
    echo "Using defaults: USB=$USB_DEVICE, P3=$P3_DEVICE, P4=$P4_DEVICE"
elif [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    show_help
    exit 0
elif [ "$1" = "-l" ] || [ "$1" = "--list" ]; then
    list_devices
    exit 0
else
    # Parse arguments - check if using option format or position format
    if [[ "$1" =~ ^- ]]; then
        # Option format: --usb, --p3, --p4
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -u|--usb)
                    USB_DEVICE="$2"
                    shift 2
                    ;;
                -3|--p3)
                    P3_DEVICE="$2"
                    shift 2
                    ;;
                -4|--p4)
                    P4_DEVICE="$2"
                    shift 2
                    ;;
                -h|--help)
                    show_help
                    exit 0
                    ;;
                -l|--list)
                    list_devices
                    exit 0
                    ;;
                *)
                    echo "Error: Unknown option '$1'"
                    echo "Use --help for usage information"
                    exit 1
                    ;;
            esac
        done
        
        # Validate all required options are provided
        if [ -z "$USB_DEVICE" ] || [ -z "$P3_DEVICE" ] || [ -z "$P4_DEVICE" ]; then
            echo "Error: All three device paths must be provided (--usb, --p3, --p4)"
            echo "Use --help for usage information"
            exit 1
        fi
    else
        # Position format: USB_DEVICE P3_DEVICE P4_DEVICE
        if [ $# -ne 3 ]; then
            echo "Error: Manual mode requires exactly 3 arguments: USB_DEVICE P3_DEVICE P4_DEVICE"
            echo "Use --help for usage information"
            exit 1
        fi
        USB_DEVICE="$1"
        P3_DEVICE="$2"
        P4_DEVICE="$3"
    fi
    
    echo "Manual mode: USB=$USB_DEVICE, P3=$P3_DEVICE, P4=$P4_DEVICE"
fi

# Validate all devices exist
echo "Validating devices..."
if ! check_device "$USB_DEVICE"; then
    echo "Error: USB device '$USB_DEVICE' does not exist or is not a block device"
    exit 1
fi

if ! check_device "$P3_DEVICE"; then
    echo "Error: P3 device '$P3_DEVICE' does not exist or is not a block device"
    exit 1
fi

if ! check_device "$P4_DEVICE"; then
    echo "Error: P4 device '$P4_DEVICE' does not exist or is not a block device"
    exit 1
fi

# Set up cleanup on script exit and interrupt (only needed when mounting)
trap cleanup EXIT INT TERM

# Create mount points
mkdir -p "$PARTITION3_MOUNTPOINT" "$PARTITION4_MOUNTPOINT" "$USB_MOUNTPOINT" || {
    echo "Error: Failed to create mount points"
    exit 1
}

# Mount USB drive
echo "Mounting USB drive: $USB_DEVICE"
if ! mount_drive "$USB_DEVICE" "$USB_MOUNTPOINT"; then
    echo "Error: Failed to mount USB drive"
    exit 1
fi

# Set deploy directory
DEPLOY_DIR="$USB_MOUNTPOINT/deploy"

if [ ! -d "$DEPLOY_DIR" ]; then
    echo "Error: deploy directory not found in USB drive"
    exit 1
else
    echo "Deploy directory found in USB drive: contents: $(ls -la $DEPLOY_DIR)"
fi

# Check partition formats before mounting
echo "Checking partition formats..."
if ! check_partition_format "$P3_DEVICE" "vfat"; then
    echo "Error: Partition 3 ($P3_DEVICE) must be FAT32 format"
    exit 1
fi

if ! check_partition_format "$P4_DEVICE" "ext4"; then
    echo "Error: Partition 4 ($P4_DEVICE) must be ext4 format"
    exit 1
fi

# Mount partitions
echo "Mounting partitions..."
if ! mount_drive "$P3_DEVICE" "$PARTITION3_MOUNTPOINT"; then
    echo "Error: Failed to mount partition 3"
    exit 1
fi

if ! mount_drive "$P4_DEVICE" "$PARTITION4_MOUNTPOINT"; then
    echo "Error: Failed to mount partition 4"
    exit 1
fi

# Verify mount points are mounted
if ! mountpoint -q "$PARTITION3_MOUNTPOINT"; then
    echo "Error: Partition 3 mount point '$PARTITION3_MOUNTPOINT' is not mounted"
    exit 1
fi

if ! mountpoint -q "$PARTITION4_MOUNTPOINT"; then
    echo "Error: Partition 4 mount point '$PARTITION4_MOUNTPOINT' is not mounted"
    exit 1
fi

if ! mountpoint -q "$USB_MOUNTPOINT"; then
    echo "Error: USB mount point '$USB_MOUNTPOINT' is not mounted"
    exit 1
fi

# Check if source files exist
if [ ! -f "$DEPLOY_DIR/HVISOR_UEFI.EFI" ]; then
    echo "Error: HVISOR_UEFI.EFI not found in '$DEPLOY_DIR'"
    exit 1
fi

if [ ! -d "$DEPLOY_DIR/DEPLOY_OVERLAY" ]; then
    echo "Error: DEPLOY_OVERLAY directory not found in '$DEPLOY_DIR'"
    exit 1
fi

# Copy HVISOR_UEFI.EFI to partition 3
echo "Copying HVISOR_UEFI.EFI to partition 3..."
cp -v "$DEPLOY_DIR/HVISOR_UEFI.EFI" "$PARTITION3_MOUNTPOINT/"

# Copy DEPLOY_OVERLAY to partition 4
echo "Copying DEPLOY_OVERLAY to partition 4..."
cp -rv "$DEPLOY_DIR/DEPLOY_OVERLAY"/* "$PARTITION4_MOUNTPOINT/"

# Copy modules to root linux ROOTFS
echo "Copying modules..."
cp -r "$DEPLOY_DIR/root_linux_kernel_modules_6_11_6/lib/modules" "$PARTITION4_MOUNTPOINT/lib/"

echo "Deployment completed successfully!"